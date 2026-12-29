import CryptoKit
import Darwin
import FugueCodingAgents
import os
import XCTest
import CTerminal
@testable import Fugue

extension FeishuBridgeTests {
    @MainActor
    func testAgentStopHookCompletesTurnImmediatelyWithoutSettleWait() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        // Without the hook, completion would wait for a full minute of silence.
        coordinator.idleCompletionSettleInterval = 60
        var screenText = "Claude ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (transcript: FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, thinkingPreview: nil, recentTools: [], narrationSteps: [], totalToolCount: 0, turnState: .streaming), modifiedAt: Date())
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true, appID: "cli_hook_1", appSecret: "sec_hook_1", targetID: "ou_owner_hook",
            receiveIDType: .openID, allowInboundControl: true, ownerOpenID: "ou_owner_hook"
        ))
        let rawHookBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawHookBinding)
        XCTAssertFalse(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "PreToolUse"), "Only Stop is used")

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_hook_turn", messageID: "om_hook_turn", rootID: binding.rootMessageID, parentID: binding.rootMessageID,
            chatID: "p2p_hook", chatType: "p2p", senderOpenID: "ou_owner_hook", text: "修复这个问题"
        )))
        screenText += "⏺ Fixed the bug and ran the tests.\n"
        let rawWorking = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let working = try XCTUnwrap(rawWorking)
        XCTAssertEqual(working.activityState, .working, "Transcript still streaming and no hook yet: the turn keeps running")

        XCTAssertTrue(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        let rawDone = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let done = try XCTUnwrap(rawDone)
        XCTAssertEqual(done.activityState, .idle, "The agent's Stop hook completes the turn without waiting for silence")
        XCTAssertNil(done.pendingCompletionNotifyOpenID, "Completion mention was delivered")
        let finalCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(finalCard.contains("<at id=ou_owner_hook></at>"))
        XCTAssertTrue(finalCard.contains("Fixed the bug and ran the tests."))
    }

    @MainActor
    func testPreAgentShellScrollbackIsStrippedWhenBindingAndTransitioningToTrackA() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent("agy")
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Antigravity CLI"
        try await waitForProcess(in: pane)

        let currentScreen = """
        ~/repos ✔ cd ../../../
        ~/repos ✔ ls
        Games   Features   build-tools-platform
        ~/repos/Fugue feat/feishu-turn-completion-mention !? ✔ agy --dangerously-skip-permissions

              ▄▀▀▄        Antigravity CLI 1.5.9
             ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)
            ▀▀▀▀▀▀▀▀      Orchestrator (Carbon)
        """
        var trackALines: [String]? = nil

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test_pre",
            appSecret: "sec_test_pre",
            targetID: "oc_chat_pre",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let initialCard = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        XCTAssertFalse(initialCard.contains("cd ../../../"))
        XCTAssertFalse(initialCard.contains("AGame"))
        XCTAssertFalse(initialCard.contains("agy --dangerously-skip-permissions"))
        XCTAssertTrue(initialCard.contains("Antigravity CLI 1.5.9"))

        trackALines = ["> 排查原因", "", "  已修复完成。"]
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "Initial banner card transitions in-place to Track A without sealing a separate pre-agent card")
        let updatedCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(updatedCard.contains("cd ../../../"))
        XCTAssertFalse(updatedCard.contains("AGame"))
        XCTAssertTrue(updatedCard.contains("已修复完成。"))
    }

    @MainActor
    func testCursorCLICardStripsStartupWelcomeAndTransitionsCleanlyToTrackA() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent("cursor-agent")
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Cursor Agent"
        try await waitForProcess(in: pane)

        var currentScreen = """
        ~/repos/Fugue fix/session-restore-last-window !? ✔ agent --yolo

          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /skills to give Cursor specialized knowledge for tasks.

          → Plan, search, build anything

          Gemini 4 Neon 1M Extra High · MAX                                     Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        var trackALines: [String]? = nil

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test_cursor_welcome",
            appSecret: "sec_test_cursor_welcome",
            targetID: "oc_chat_cursor",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        // 1. Freshly opened Cursor CLI: initial card must NOT leak welcome header, tips, composer, or git footer.
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let initialCard = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        XCTAssertFalse(initialCard.contains("v2026.11.22"))
        XCTAssertFalse(initialCard.contains("Tip: Use /skills"))
        XCTAssertFalse(initialCard.contains("Plan, search, build anything"))
        XCTAssertFalse(initialCard.contains("Run Everything"))
        XCTAssertFalse(initialCard.contains("fix/session-restore-last-window"))
        XCTAssertFalse(initialCard.contains("agent --yolo"))

        // 2. While Track A opens, live Track B must still hide spinner, mid-turn Tip, follow-ups box, and draft.
        currentScreen = """
          Cursor Agent
          v2026.11.22-e9042b2
          Tip: Use /skills to give Cursor specialized knowledge for tasks.

          优化一下输出卡片
          正在分析清理规则。

         ┌─ follow-ups ────────────────────────────────────────────────────┐
         │ ○ 待会再跑个测试                                                 │
         │ enter steer · ↑ select/edit · esc cancel                        │
         └─────────────────────────────────────────────────────────────────┘

         ⠠⠛ Running  174.01k tokens
            Tip: Use /mcp to connect Cursor to your tools and data sources.

          → 继续输入草稿

          2 tasks
          Gemini 4 Neon 1M Extra High · MAX · 25.7%                         Run Everything
          ~/repos/Fugue · fix/session-restore-last-window
        """
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let streamingCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(streamingCard.contains("正在分析清理规则。"))
        XCTAssertFalse(streamingCard.contains("v2026.11.22"))
        XCTAssertFalse(streamingCard.contains("Tip: Use /skills"))
        XCTAssertFalse(streamingCard.contains("Tip: Use /mcp"))
        XCTAssertFalse(streamingCard.contains("follow-ups"))
        XCTAssertFalse(streamingCard.contains("174.01k tokens"))
        XCTAssertFalse(streamingCard.contains("继续输入草稿"))
        XCTAssertFalse(streamingCard.contains("2 tasks"))

        // 3. Track A takes over in-place on the same card without sealing an extra welcome card.
        trackALines = ["> 优化一下输出卡片", "", "● Glob(Sources/**/*.swift)", "", "  已清理欢迎语和终端噪音。"]
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let finalCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(finalCard.contains("已清理欢迎语和终端噪音。"))
        XCTAssertFalse(finalCard.contains("v2026.11.22"))
    }

    @MainActor
    func testMultiSegmentTopicDoesNotCrashWhenScreenShrinksOnExit() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        var currentScreenLines = [
            "⏺ Narrative update number 1",
            "  detail line 1"
        ]
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in currentScreenLines.joined(separator: "\n") }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_exit_shrink",
            appSecret: "sec_exit_shrink",
            targetID: "ou_owner_shrink",
            receiveIDType: .openID
        ))

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        currentScreenLines.append(contentsOf: [
            "> Second step",
            "⏺ Narrative update two",
            "  detail line two"
        ])
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        currentScreenLines.append(contentsOf: [
            "> Third step",
            "⏺ Narrative update three",
            "  final agent summary line"
        ])
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 3, "Precondition: multiple segment cards created")
        let tailCardID = try XCTUnwrap(mockMessaging.repliedCards.last?.id)

        // Simulate Claude Code exiting its TUI back to a short shell prompt (triggering `ingest`'s reset branch)
        // right before `tickStreamingLoop` finalizes the exited topic.
        mockMessaging.patchedCards.removeAll()
        currentScreenLines = ["~/repos/Fugue % "]
        pane.exited = 0
        await coordinator.tickStreamingLoop()

        XCTAssertNil(coordinator.boundTopics[pane.id], "Exited pane must be unbound after finalizing cards")
        let rootExitPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == bound.rootMessageID })
        XCTAssertTrue(String(decoding: rootExitPatch.data, as: UTF8.self).contains("已退出"))

        let tailExitPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == tailCardID })
        let tailExitStr = String(decoding: tailExitPatch.data, as: UTF8.self)
        XCTAssertTrue(tailExitStr.contains("已退出"), "Tail segment card must transition to 已退出")
        XCTAssertTrue(tailExitStr.contains("final agent summary line"), "Pre-exit output must be preserved")
        XCTAssertFalse(tailExitStr.contains("~/repos/Fugue %"), "Short post-exit shell prompt must not overwrite agent output")
    }

    func testQRCodeGeneratorCachesRepeatedLookups() {
        FeishuQRCodeGenerator.clearCache()
        let url = "https://accounts.feishu.cn/oauth/v1/app/registration?user_code=CACHE1"
        let first = FeishuQRCodeGenerator.generateImage(from: url, dimension: 124)
        let second = FeishuQRCodeGenerator.generateImage(from: "  \(url)  ", dimension: 124)
        let differentSize = FeishuQRCodeGenerator.generateImage(from: url, dimension: 176)
        let differentURL = FeishuQRCodeGenerator.generateImage(from: url + "&v=2", dimension: 124)

        XCTAssertNotNil(first)
        XCTAssertTrue(first === second, "Identical trimmed QR content and dimension must hit cache")
        XCTAssertFalse(first === differentSize, "Different dimension must generate its own image")
        XCTAssertFalse(first === differentURL, "Different URL must generate its own image")
    }

    func testLongConnectionClientBreaksRetainCycleOnDeinitWithoutExplicitStop() async {
        final class FailingURLProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingURLProtocol.self]
        let session = URLSession(configuration: config)

        weak var weakClient: FeishuLongConnectionClient?
        do {
            let client = FeishuLongConnectionClient(session: session)
            weakClient = client
            client.start(preferences: FeishuBridgePreferences(
                enabled: true,
                appID: "cli_leak_test",
                appSecret: "sec_leak_test",
                targetID: "ou_leak_test"
            ))
            // Allow loop task to enter its first retry sleep before dropping strong reference.
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        for _ in 0..<20 where weakClient != nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakClient, "FeishuLongConnectionClient must deallocate without explicit stop()")
    }

    func testLongConnectionClientConcurrentStartRestartSupersedesPriorRunsCleanly() async {
        final class DelayedFailURLProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedFailURLProtocol.self]
        let session = URLSession(configuration: config)

        final class StopStateRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var statesAfterStop: [FeishuConnectionState] = []
            private var stopped = false

            func record(_ state: FeishuConnectionState) {
                lock.withLock {
                    if stopped { statesAfterStop.append(state) }
                }
            }

            func markStopped() {
                lock.withLock { stopped = true }
            }

            var lateStates: [FeishuConnectionState] {
                lock.withLock { statesAfterStop }
            }
        }
        let recorder = StopStateRecorder()

        weak var weakClient: FeishuLongConnectionClient?
        do {
            let client = FeishuLongConnectionClient(session: session)
            weakClient = client
            client.onStateChange = { state in
                recorder.record(state)
            }
            let prefs = FeishuBridgePreferences(
                enabled: true,
                appID: "cli_race_test",
                appSecret: "sec_race_test",
                targetID: "ou_race_test"
            )
            // Rapidly restart multiple times and then stop; superseded runs must not emit state after stop().
            for _ in 0..<10 {
                client.start(preferences: prefs)
            }
            client.stop()
            recorder.markStopped()
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        for _ in 0..<20 where weakClient != nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNil(weakClient, "Client must deallocate cleanly after rapid restarts + stop")
        let lateStates = recorder.lateStates
        XCTAssertTrue(lateStates.isEmpty, "Superseded runs must not emit connection states after stop(), got: \(lateStates)")
    }

    @MainActor
    func testExpiredPendingTurnBridgeClearsStuckCompletionNotifyWithoutSpuriousMention() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.pendingTurnBridgeWindow = 0.05
        coordinator.terminalCaptureProvider = { _ in "Claude ready\n" }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_stuck_1",
            appSecret: "sec_stuck_1",
            targetID: "ou_owner_stuck",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_stuck"
        ))

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)

        // Deliver a prompt that produces zero terminal delta, zero working transition, and zero transcript update.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_stuck_prompt",
            messageID: "om_stuck_prompt",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_stuck",
            chatType: "p2p",
            senderOpenID: "ou_owner_stuck",
            text: "ignored prompt"
        )))
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.pendingCompletionNotifyOpenID, "ou_owner_stuck")

        try await Task.sleep(nanoseconds: 80_000_000)
        let rawAfterExpiry = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let afterExpiry = try XCTUnwrap(rawAfterExpiry)
        XCTAssertNil(afterExpiry.pendingTurnPrompt)
        XCTAssertNil(afterExpiry.pendingTurnSentAt)
        XCTAssertNil(afterExpiry.pendingCompletionNotifyOpenID, "Stuck pendingCompletionNotifyOpenID must clear after bridge window expires with no activity")
        XCTAssertEqual(afterExpiry.activityState, .idle)
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementGenerationCount, 0)
        let lastPatched = mockMessaging.patchedCards.last.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
        XCTAssertFalse(lastPatched.contains("<at id=ou_owner_stuck></at>"), "Must not send a false completion mention when no turn output/working was observed")
    }

    @MainActor
    func testPerPaneDictionariesCleanedOnUnbindDisconnectAndGuardedHooks() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in "Claude ready\n" }
        coordinator.trackAStreamLinesProvider = { _ in ["> hello", "", "  hi"] }

        // Hook while bridge is disabled must not insert into hookTurnEndedAtByPane.
        XCTAssertFalse(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 0)

        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_clean_1",
            appSecret: "sec_clean_1",
            targetID: "ou_owner_clean",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_clean"
        ))

        // Hook for unbound pane must not insert into hookTurnEndedAtByPane.
        XCTAssertFalse(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 0)

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        XCTAssertEqual(coordinator.trackedTrackAStreamPaneCount, 1)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_clean_turn",
            messageID: "om_clean_turn",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_clean",
            chatType: "p2p",
            senderOpenID: "ou_owner_clean",
            text: "hello"
        )))
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementGenerationCount, 1)
        XCTAssertTrue(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 1)

        coordinator.unbindPane(pane.id)
        XCTAssertEqual(coordinator.trackedTrackAStreamPaneCount, 0)
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementCount, 0)
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementGenerationCount, 0)
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 0)

        // Re-bind and verify disconnectBot clears all per-pane state as well.
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(coordinator.trackedTrackAStreamPaneCount, 1)
        XCTAssertTrue(coordinator.handleAgentHook(paneID: pane.id, agent: "claude", event: "Stop"))
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 1)

        coordinator.disconnectBot()
        XCTAssertEqual(coordinator.trackedTrackAStreamPaneCount, 0)
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementCount, 0)
        XCTAssertEqual(coordinator.trackedTurnAcknowledgementGenerationCount, 0)
        XCTAssertEqual(coordinator.trackedHookTurnEndedPaneCount, 0)
    }

    @MainActor
    func testPersistBindingsSkipsRedundantUserDefaultsWrites() {
        final class CountingDefaults: UserDefaults {
            var bindingsWriteCount = 0
            override func set(_ value: Any?, forKey defaultName: String) {
                if defaultName == "feishuBridgeTopicBindings" {
                    bindingsWriteCount += 1
                }
                super.set(value, forKey: defaultName)
            }
        }

        let suiteName = "fugue.test.persist.\(UUID().uuidString)"
        let countingDefaults = CountingDefaults(suiteName: suiteName)!
        defer { countingDefaults.removeTestSuite(named: suiteName) }

        let coordinator = FeishuBridgeCoordinator(defaults: countingDefaults, messaging: MockFeishuMessaging())
        defer { coordinator.stop() }

        coordinator.unbindPane(UUID())
        XCTAssertEqual(countingDefaults.bindingsWriteCount, 1, "First persist writes initial empty snapshot")
        coordinator.unbindPane(UUID())
        XCTAssertEqual(countingDefaults.bindingsWriteCount, 1, "Identical bindings payload must skip redundant UserDefaults write")
        coordinator.disconnectBot()
        XCTAssertEqual(countingDefaults.bindingsWriteCount, 1, "Disconnecting with already-empty bindings must not rewrite identical payload")
    }

    @MainActor
    func testLastSignatureUsesCompactSHA256AndSidecarPreservesExitTextAcrossRestart() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        pane.title = "Codex"
        try await waitForProcess(in: pane)

        let uniqueOutput = "SIDECAR_PRESERVED_TERMINAL_OUTPUT_987654\nSecond line preserved across restart"
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.disconnectBot() }
        coordinator.terminalCaptureProvider = { _ in uniqueOutput + "\n⠙ Working on analysis..." }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sidecar_1",
            appSecret: "sec_sidecar_1",
            targetID: "ou_owner_sidecar",
            receiveIDType: .openID
        ))

        // Non-standard test UserDefaults must isolate sidecar files inside temporaryDirectory, never user Application Support.
        XCTAssertTrue(
            coordinator.exitCacheDirectoryURL.path.hasPrefix(FileManager.default.temporaryDirectory.path),
            "Test sidecar cache must stay isolated in temporaryDirectory, got \(coordinator.exitCacheDirectoryURL.path)"
        )

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        XCTAssertTrue(bound.lastSignature.hasPrefix("sha256:"), "lastSignature must store compact sha256 digest, got \(bound.lastSignature)")
        XCTAssertEqual(bound.lastSignature.utf8.count, 71)
        XCTAssertEqual(bound.lastSegmentIndex, 1)

        // Verify UserDefaults does NOT store the raw terminal output text.
        let persistedData = try XCTUnwrap(defaults.data(forKey: "feishuBridgeTopicBindings"))
        let persistedJSON = String(decoding: persistedData, as: UTF8.self)
        XCTAssertFalse(persistedJSON.contains("SIDECAR_PRESERVED_TERMINAL_OUTPUT_987654"), "UserDefaults must not store raw terminal output")
        XCTAssertTrue(persistedJSON.contains("sha256:"))

        // Flushing on `stop()` writes the sidecar file synchronously for crash/quit recovery.
        coordinator.stop()
        let sidecarURL = coordinator.exitCacheFileURL(for: pane.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path), "stop() must flush sidecar exit-text file to disk")
        let diskText = try String(contentsOf: sidecarURL, encoding: .utf8)
        XCTAssertTrue(diskText.contains("SIDECAR_PRESERVED_TERMINAL_OUTPUT_987654"))

        // Simulate app restart with a fresh workspace model (without the old pane) and a fresh coordinator reading the same UserDefaults.
        mockMessaging.patchedCards.removeAll()
        let restartedModel = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { restartedModel.closeAll() }
        let restarted = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [restartedModel] }
        )
        defer { restarted.stop() }
        await restarted.tickStreamingLoop()

        XCTAssertNil(restarted.boundTopics[pane.id], "Orphaned binding must be finalized and removed after restart")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path), "finalizeExitedTopic must delete sidecar file")

        let rootPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == bound.rootMessageID })
        XCTAssertTrue(String(decoding: rootPatch.data, as: UTF8.self).contains("已退出"))

        let segPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == bound.streamingMessageID })
        let segStr = String(decoding: segPatch.data, as: UTF8.self)
        XCTAssertTrue(segStr.contains("已退出"))
        XCTAssertTrue(segStr.contains("SIDECAR_PRESERVED_TERMINAL_OUTPUT_987654"), "Restarted exited card must preserve terminal output via sidecar")
        XCTAssertTrue(segStr.contains("Second line preserved across restart"))
    }

    @MainActor
    func testSidecarExitCacheDeletesOnUnbindAndDisconnectAndCapsAt16KB() async throws {
        // 1. UTF-8 byte cap at 16 KB never splits multi-byte characters.
        let hugeChinese = String(repeating: "测", count: 8_000) // 24,000 UTF-8 bytes
        let capped = FeishuBridgeCoordinator.cappedExitCacheText(hugeChinese)
        XCTAssertLessThanOrEqual(capped.utf8.count, 16 * 1024)
        XCTAssertGreaterThan(capped.utf8.count, 16 * 1024 - 4)

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let paneA = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        paneA.title = "Codex"
        try await waitForProcess(in: paneA)
        let paneB = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        paneB.title = "claude"
        try await waitForProcess(in: paneB)

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.disconnectBot() }
        coordinator.terminalCaptureProvider = { p in
            p.id == paneA.id ? "Pane A output line" : "Pane B output line"
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_sidecar_del",
            appSecret: "sec_sidecar_del",
            targetID: "ou_owner_del",
            receiveIDType: .openID
        ))

        coordinator.exitCacheFlushInterval = 0.05
        _ = try await coordinator.syncPaneInternal(pane: paneA, in: model, force: true, allowCreateTopic: true)
        let fileA = coordinator.exitCacheFileURL(for: paneA.id)
        let fileB = coordinator.exitCacheFileURL(for: paneB.id)

        // Verify throttled background async flush writes sidecar file without requiring stop().
        let flushDeadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: fileA.path) && Date() < flushDeadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "Throttled async flush must persist sidecar off-main")

        // Verify stop() synchronously flushes pending writes immediately even with a long throttle interval.
        coordinator.exitCacheFlushInterval = 60.0
        _ = try await coordinator.syncPaneInternal(pane: paneB, in: model, force: true, allowCreateTopic: true)
        coordinator.stop()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // 2. unbindPane removes only paneA's sidecar file immediately.
        coordinator.unbindPane(paneA.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path), "unbindPane must delete sidecar file for unbound pane")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path), "unbindPane must leave other panes' sidecar files intact")

        // 3. disconnectBot cleans up all remaining sidecar files & isolated temp dir.
        coordinator.disconnectBot()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path), "disconnectBot must delete remaining sidecar files")
        XCTAssertFalse(FileManager.default.fileExists(atPath: coordinator.exitCacheDirectoryURL.path), "disconnectBot must clean up isolated temp cache dir")
    }

    @MainActor
    func testRestoredBufferWithEmptyLastSentPayloadsStillRecoversSidecarOnExitAndUnbind() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.english) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        let paneExit = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        paneExit.title = "Codex"
        try await waitForProcess(in: paneExit)
        let paneUnbind = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        paneUnbind.title = "Codex"
        try await waitForProcess(in: paneUnbind)

        let coord1 = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coord1.disconnectBot() }
        coord1.terminalCaptureProvider = { p in
            p.id == paneExit.id
                ? "SIDECAR_RECOVERED_AFTER_RESTORE_EXIT\n⠙ Working..."
                : "SIDECAR_RECOVERED_AFTER_RESTORE_UNBIND\n⠙ Working..."
        }
        coord1.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_restore_1",
            appSecret: "sec_restore_1",
            targetID: "ou_owner_restore",
            receiveIDType: .openID
        ))

        let rawBoundExit = try await coord1.syncPaneInternal(pane: paneExit, in: model, force: true, allowCreateTopic: true)
        let boundExit = try XCTUnwrap(rawBoundExit)
        let rawBoundUnbind = try await coord1.syncPaneInternal(pane: paneUnbind, in: model, force: true, allowCreateTopic: true)
        let boundUnbind = try XCTUnwrap(rawBoundUnbind)
        coord1.stop()

        let exitSidecar = coord1.exitCacheFileURL(for: paneExit.id)
        let unbindSidecar = coord1.exitCacheFileURL(for: paneUnbind.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exitSidecar.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unbindSidecar.path))

        // Restart coordinator with the same live panes: force a lazy `streamBuffers` restore whose
        // `lastSentPayloadByCardID` stays empty (via interactive resume picker -> `rebaselineToCurrentHistory`,
        // which leaves `streamBuffers[id]` non-nil with empty `segmentCardIDs` and `lastSentPayloadByCardID = [:]`).
        let coord2 = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coord2.stop() }
        coord2.terminalCaptureProvider = { _ in
            """
            Resume Session
            ❯ 1. Previous task
            Enter to select · Esc to cancel
            """
        }
        _ = try await coord2.syncPaneInternal(pane: paneExit, in: model, force: false, allowCreateTopic: false)
        _ = try await coord2.syncPaneInternal(pane: paneUnbind, in: model, force: false, allowCreateTopic: false)

        // 1. Exit paneExit -> finalizeExitedTopic must still read & preserve sidecar text before deleting it.
        mockMessaging.patchedCards.removeAll()
        coord2.terminalCaptureProvider = { _ in "" }
        paneExit.exited = 0
        await coord2.tickStreamingLoop()

        XCTAssertFalse(FileManager.default.fileExists(atPath: exitSidecar.path), "Exit sidecar must be deleted after finalize")
        let exitSegPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == boundExit.streamingMessageID })
        let exitSegStr = String(decoding: exitSegPatch.data, as: UTF8.self)
        XCTAssertTrue(exitSegStr.contains("已退出"))
        XCTAssertTrue(exitSegStr.contains("SIDECAR_RECOVERED_AFTER_RESTORE_EXIT"), "Restored buffer without raw tail payload must still recover sidecar on exit")

        // 2. Unbind paneUnbind -> unbindPane must also read & preserve sidecar text before deleting it.
        mockMessaging.patchedCards.removeAll()
        coord2.unbindPane(paneUnbind.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unbindSidecar.path), "Unbind sidecar must be deleted immediately")
        let unbindDeadline = Date().addingTimeInterval(2.0)
        while !mockMessaging.patchedCards.contains(where: { $0.messageID == boundUnbind.streamingMessageID }) && Date() < unbindDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let unbindSegPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == boundUnbind.streamingMessageID })
        let unbindSegStr = String(decoding: unbindSegPatch.data, as: UTF8.self)
        XCTAssertTrue(unbindSegStr.contains("已退出"))
        XCTAssertTrue(unbindSegStr.contains("SIDECAR_RECOVERED_AFTER_RESTORE_UNBIND"), "Restored buffer without raw tail payload must still recover sidecar on unbind")
    }

    @MainActor
    func testClearingStaleSidecarWithEmptyTextAfterRestartDeletesOnDiskFile() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        pane.title = "Codex"
        try await waitForProcess(in: pane)

        let coord1 = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coord1.disconnectBot() }
        coord1.terminalCaptureProvider = { _ in "STALE_TURN_ONE_OUTPUT_MUST_BE_CLEARED" }
        coord1.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_clear_stale",
            appSecret: "sec_clear_stale",
            targetID: "ou_owner_clear",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_clear"
        ))

        let rawBound = try await coord1.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)
        coord1.stop()
        let sidecarURL = coord1.exitCacheFileURL(for: pane.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        // Restart coordinator (lastWrittenExitCacheTextByPane is empty / disk state unknown),
        // then start a fresh empty turn via inbound user prompt -> must queue deletion of stale sidecar!
        let coord2 = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coord2.stop() }
        coord2.terminalCaptureProvider = { _ in "STALE_TURN_ONE_OUTPUT_MUST_BE_CLEARED" }
        _ = await coord2.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_new_turn_after_restart",
            messageID: "om_user_turn_2",
            rootID: bound.rootMessageID,
            parentID: bound.streamingMessageID,
            chatID: "p2p_clear",
            chatType: "p2p",
            senderOpenID: "ou_owner_clear",
            text: "Start fresh turn two"
        )))
        coord2.stop()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sidecarURL.path),
            "Clearing sidecar with empty text after restart must delete stale on-disk file even when lastWritten cache was empty"
        )
    }

    @MainActor
    func testUnbindDuringInFlightSyncDoesNotResurrectBindingOrSidecar() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        pane.title = "Codex"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.disconnectBot() }
        var screen = "Initial turn output"
        coordinator.terminalCaptureProvider = { _ in screen }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_race_unbind",
            appSecret: "sec_race_unbind",
            targetID: "ou_owner_race",
            receiveIDType: .openID
        ))

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        coordinator.stop()
        let sidecarURL = coordinator.exitCacheFileURL(for: pane.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))

        // Trigger a new reply card during sync and call unbindPane mid-await.
        mockMessaging.onReplyCardInThread = { [weak coordinator] _ in
            await MainActor.run {
                coordinator?.unbindPane(pane.id)
            }
        }
        screen = String(repeating: "Overflow line for second segment card\n", count: 500)
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        coordinator.stop()

        XCTAssertNil(coordinator.boundTopics[pane.id], "In-flight sync resuming after unbindPane must not resurrect boundTopics")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path), "In-flight sync resuming after unbindPane must not resurrect sidecar file")
    }

    func testSlashEscCommandParsing() {
        XCTAssertEqual(FeishuSlashCommand.parse("/esc"), .esc(prompt: ""))
        XCTAssertEqual(FeishuSlashCommand.parse("  /ESC  "), .esc(prompt: ""))
        XCTAssertEqual(FeishuSlashCommand.parse("/esc 改成方案 B"), .esc(prompt: "改成方案 B"))
        XCTAssertEqual(FeishuSlashCommand.parse("/esc\t只看 SessionRestore.swift"), .esc(prompt: "只看 SessionRestore.swift"))
        XCTAssertEqual(FeishuSlashCommand.parse("/esc\n第一点\n第二点"), .esc(prompt: "第一点\n第二点"))
        XCTAssertEqual(FeishuSlashCommand.parseEscFollowUp(from: "/esc"), "")
        XCTAssertEqual(FeishuSlashCommand.parseEscFollowUp(from: "/esc 继续排查"), "继续排查")
        XCTAssertFalse(FeishuSlashCommand.esc(prompt: "").isCollaboratorCommand)

        for nonEsc in ["/escape", "/escfoo", "/esc-now", "esc", "please /esc", ""] {
            XCTAssertNil(FeishuSlashCommand.parseEscFollowUp(from: nonEsc), "Expected \(nonEsc) not to match /esc")
        }
    }

    @MainActor
    func testSlashEscBareAndFollowUpInterruptBoundTopicWithSettleAndPermissions() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex"),
            label: "Codex"
        ))
        pane.title = "Codex"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.disconnectBot() }
        coordinator.interruptFollowUpMinDelay = 0.02
        coordinator.interruptFollowUpSettleTimeout = 0.25
        coordinator.interruptFollowUpPollInterval = 0.01

        var currentScreen = "PARTIAL_OUTPUT_BEFORE_ESC\n⠙ Working..."
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_esc_test",
            appSecret: "sec_esc_test",
            targetID: "ou_owner_esc",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_esc",
            collaboratorGrants: [
                FeishuCollaboratorGrant(
                    granteeOpenID: "ou_collab_esc",
                    granteeName: "Colleague",
                    scope: .global
                )
            ]
        ))

        let rawBound = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let bound = try XCTUnwrap(rawBound)

        var events: [String] = []
        var onEscSent: (() -> Void)?
        coordinator.keyDeliveryObserver = { paneID, keySpec in
            guard paneID == pane.id else { return }
            if keySpec == "esc" {
                events.append("key:esc")
                onEscSent?()
            }
        }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            guard paneID == pane.id else { return }
            events.append("text:\(text)|submit:\(submit)")
        }

        // 1. Bare `/esc` replying to a message whose parent had an image:
        //    must send ONLY `esc`, NOT pull in the quoted image, seal partial output, reset state to idle, and confirm.
        mockMessaging.snapshotsByMessageID["om_prev_img_prompt"] = FeishuQuotedMessageSnapshot(
            messageID: "om_prev_img_prompt",
            msgType: "image",
            imageReferences: [FeishuImageReference(messageID: "om_prev_img_prompt", imageKey: "img_old_should_not_resend")]
        )
        let repliesBeforeBare = mockMessaging.repliedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_bare",
            messageID: "om_esc_bare",
            rootID: bound.rootMessageID,
            parentID: "om_prev_img_prompt",
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_owner_esc",
            text: "/esc"
        )))
        XCTAssertEqual(events, ["key:esc"], "Bare /esc must send only the Esc key and never type text or resend quoted images")
        XCTAssertTrue(mockMessaging.downloadedImageRequests.isEmpty, "Bare /esc must not download quoted parent images")
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeBare + 1)
        let bareConfirm = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(bareConfirm.contains("Interrupt (Esc) sent to terminal"), bareConfirm)
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.activityState, .idle)
        XCTAssertNil(coordinator.boundTopics[pane.id]?.pendingTurnPrompt)
        XCTAssertNil(coordinator.boundTopics[pane.id]?.pendingCompletionNotifyOpenID)
        let sealedPrevPatch = mockMessaging.patchedCards.last { $0.messageID == bound.streamingMessageID }
        XCTAssertNotNil(sealedPrevPatch, "Previous unsealed streaming card should be sealed before bare /esc confirmation")
        if let sealedPrevPatch {
            let sealedStr = String(decoding: sealedPrevPatch.data, as: UTF8.self)
            XCTAssertTrue(sealedStr.contains("PARTIAL_OUTPUT_BEFORE_ESC"), sealedStr)
        }

        // 2. `/esc <new instruction>` while actively working:
        //    sends `esc` FIRST, waits until screen settles out of `.working`, then types the follow-up prompt.
        events.removeAll()
        currentScreen = "RUNNING_OLD_TASK\n⠙ Working..."
        var settledBeforeText = false
        onEscSent = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                currentScreen = "RUNNING_OLD_TASK\nInterrupted by user\n› "
                settledBeforeText = true
            }
        }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_followup",
            messageID: "om_esc_followup",
            rootID: bound.rootMessageID,
            parentID: coordinator.boundTopics[pane.id]?.streamingMessageID,
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_owner_esc",
            text: "/esc 改成只修 SessionRestore.swift"
        )))
        onEscSent = nil
        XCTAssertTrue(settledBeforeText, "Follow-up prompt should wait for the working spinner to settle after Esc")
        XCTAssertEqual(events, ["key:esc", "text:改成只修 SessionRestore.swift|submit:true"])
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.activityState, .working)
        XCTAssertEqual(coordinator.boundTopics[pane.id]?.pendingTurnPrompt, "改成只修 SessionRestore.swift")
        let followUpCard = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(followUpCard.contains("改成只修 SessionRestore.swift"), followUpCard)

        // 3. `/esc <multi-line instruction>` when spinner stays busy past settle timeout:
        //    still proceeds after bounded timeout instead of stalling forever.
        events.removeAll()
        currentScreen = "STUBBORN_TASK\n⠙ Working..."
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_multiline",
            messageID: "om_esc_multiline",
            rootID: bound.rootMessageID,
            parentID: coordinator.boundTopics[pane.id]?.streamingMessageID,
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_owner_esc",
            text: "/esc\n第一步\n第二步"
        )))
        XCTAssertEqual(events, ["key:esc", "text:第一步\n第二步|submit:true"])

        // 3b. `/esc` with a direct image attachment interrupts first and then delivers the image prompt.
        let attachedImgURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-esc-img-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: attachedImgURL)
        defer { try? FileManager.default.removeItem(at: attachedImgURL) }
        mockMessaging.imageDownloadHandler = { _, _ in
            FeishuDownloadedImage(url: attachedImgURL, contentType: "image/png", byteCount: 4)
        }
        events.removeAll()
        currentScreen = "› "
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_direct_image",
            messageID: "om_esc_direct_image",
            rootID: bound.rootMessageID,
            parentID: coordinator.boundTopics[pane.id]?.streamingMessageID,
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_owner_esc",
            text: "/esc",
            msgType: "post",
            imageKeys: ["img_direct_esc"]
        )))
        XCTAssertEqual(events.count, 2, "Direct image attached to /esc must send Esc then deliver the image prompt: \(events)")
        XCTAssertEqual(events.first, "key:esc")
        XCTAssertTrue(events.last?.contains(attachedImgURL.path) == true, "Follow-up prompt should reference downloaded image: \(events)")

        // 4. Unbound top-level DM `/esc` must NOT trigger Session Launcher; posts guidance notice instead.
        events.removeAll()
        let postedBeforeUnbound = mockMessaging.postedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_unbound_dm",
            messageID: "om_esc_unbound_dm",
            rootID: nil,
            parentID: nil,
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_owner_esc",
            text: "/esc"
        )))
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(coordinator.activeLaunchers.isEmpty, "Unbound /esc must not open the New Session launcher")
        XCTAssertEqual(mockMessaging.postedCards.count, postedBeforeUnbound + 1)
        let unboundCard = String(decoding: try XCTUnwrap(mockMessaging.postedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(unboundCard.contains("Interrupt Session"), unboundCard)

        // 5. Collaborator (L1) sending `/esc` or `/esc ...` is blocked with Permission Notice;
        //    neither Esc key nor literal `/esc` text is sent to the terminal.
        events.removeAll()
        let repliesBeforeCollab = mockMessaging.repliedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_esc_collab",
            messageID: "om_esc_collab",
            rootID: bound.rootMessageID,
            parentID: bound.rootMessageID,
            chatID: "p2p_esc",
            chatType: "p2p",
            senderOpenID: "ou_collab_esc",
            text: "/esc 改一下"
        )))
        XCTAssertTrue(events.isEmpty, "Collaborator must not be able to send /esc to owner's terminal")
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeCollab + 1)
        let collabNotice = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(collabNotice.contains("Permission Notice"), collabNotice)
    }

}
