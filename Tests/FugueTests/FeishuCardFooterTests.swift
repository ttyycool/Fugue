import Foundation
import FugueCodingAgents
import FugueControlProtocol
import os
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuCardFooterTests: XCTestCase {

    // MARK: - Usage & Quota Extraction

    func testSummarizeClaudeExtractsModelContextAndTurnDuration() throws {
        let steps: [[String: Any]] = [
            [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": "Summarize the build error"
                ]
            ],
            [
                "type": "assistant",
                "message": [
                    "role": "assistant",
                    "model": "claude-sonnet-4-6-20260201",
                    "stop_reason": "end_turn",
                    "usage": [
                        "input_tokens": 1200,
                        "cache_read_input_tokens": 42_000,
                        "cache_creation_input_tokens": 1_800,
                        "output_tokens": 640
                    ],
                    "content": [
                        ["type": "text", "text": "The compiler missed an import."]
                    ]
                ]
            ],
            [
                "type": "system",
                "subtype": "turn_duration",
                "durationMs": 4_250
            ]
        ]

        let transcript = try XCTUnwrap(FeishuTranscriptExtractor.summarizeClaude(steps, fileAgeSeconds: 1.0))
        let usage = try XCTUnwrap(transcript.usage)
        XCTAssertEqual(usage.model, "claude-sonnet-4-6-20260201")
        XCTAssertEqual(usage.inputTokens, 1_200)
        XCTAssertEqual(usage.cacheReadTokens, 42_000)
        XCTAssertEqual(usage.cacheCreateTokens, 1_800)
        XCTAssertEqual(usage.outputTokens, 640)
        XCTAssertEqual(usage.contextUsedTokens, 45_000)
        XCTAssertNil(usage.contextWindowTokens, "Claude without [1m] must not fabricate a 200k ceiling")
        XCTAssertNil(usage.contextPercent)
        XCTAssertEqual(usage.turnDurationSeconds ?? 0, 4.25, accuracy: 0.01)

        let fallbackFooter = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: usage,
            elapsedSeconds: nil,
            showReplyTiming: true,
            extensionSegments: []
        ))
        XCTAssertTrue(fallbackFooter.contains("claude-sonnet-4-6"), "Should compact trailing date suffix: \(fallbackFooter)")
        XCTAssertFalse(fallbackFooter.contains("/200k"), "Must never display fabricated /200k window: \(fallbackFooter)")
        XCTAssertTrue(fallbackFooter.contains("in 1.2k · out 640"), "Unexpected fallback footer: \(fallbackFooter)")
        XCTAssertTrue(fallbackFooter.contains("⏱ 4.2s") || fallbackFooter.contains("⏱ 4.3s"), "Unexpected timing: \(fallbackFooter)")

        // Explicit [1m] model still computes context percent and renders percentage-only `ctx XX%` (no x/y).
        var oneMSteps = steps
        oneMSteps[1] = [
            "type": "assistant",
            "message": [
                "role": "assistant",
                "model": "claude-opus-5-5[1m]",
                "stop_reason": "end_turn",
                "usage": [
                    "input_tokens": 2_000,
                    "cache_read_input_tokens": 185_000,
                    "cache_creation_input_tokens": 0,
                    "output_tokens": 640
                ],
                "content": [["type": "text", "text": "Done."]]
            ]
        ]
        let oneMUsage = try XCTUnwrap(FeishuTranscriptExtractor.summarizeClaude(oneMSteps, fileAgeSeconds: 1.0)?.usage)
        XCTAssertEqual(oneMUsage.contextWindowTokens, 1_000_000)
        XCTAssertEqual(oneMUsage.contextPercent, 19)
        let oneMFooter = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: oneMUsage,
            elapsedSeconds: nil,
            showReplyTiming: true,
            extensionSegments: []
        ))
        XCTAssertTrue(oneMFooter.contains("ctx 19%"), "Unexpected [1m] footer: \(oneMFooter)")
        XCTAssertFalse(oneMFooter.contains("187k"), "Footer must render percentage only without (used/window): \(oneMFooter)")
        XCTAssertFalse(oneMFooter.contains("1.0M"), "Footer must render percentage only without (used/window): \(oneMFooter)")
    }

    func testSummarizeCodexExtractsTokenCountAndQuotaWindows() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let future5h = Int(now.addingTimeInterval(3 * 3600 + 25 * 60).timeIntervalSince1970)
        let pastExpired = Int(now.addingTimeInterval(-300).timeIntervalSince1970)

        let steps: [[String: Any]] = [
            [
                "type": "session_meta",
                "payload": [
                    "id": "s-codex-1",
                    "model": "gpt-5.4"
                ]
            ],
            [
                "type": "event_msg",
                "payload": [
                    "type": "user_message",
                    "message": "Check tests"
                ]
            ],
            [
                "type": "event_msg",
                "payload": [
                    "type": "agent_message",
                    "message": "All 12 tests passed."
                ]
            ],
            [
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": [
                            "input_tokens": 30_000,
                            "cached_input_tokens": 12_000,
                            "output_tokens": 1_500,
                            "total_tokens": 31_500
                        ],
                        "model_context_window": 272_000
                    ],
                    "rate_limits": [
                        "primary": [
                            "used_percent": 34.6,
                            "window_minutes": 300,
                            "resets_at": future5h
                        ],
                        "secondary": [
                            "used_percent": 82,
                            "window_minutes": 10_080,
                            "resets_at": pastExpired
                        ]
                    ]
                ]
            ],
            [
                "type": "event_msg",
                "payload": ["type": "task_complete"]
            ]
        ]

        let transcript = try XCTUnwrap(FeishuTranscriptExtractor.summarizeCodex(steps, fileAgeSeconds: 0.5))
        let usage = try XCTUnwrap(transcript.usage)
        XCTAssertEqual(usage.model, "gpt-5.4")
        XCTAssertEqual(usage.contextUsedTokens, 31_500)
        XCTAssertEqual(usage.contextWindowTokens, 272_000)
        XCTAssertEqual(usage.quotaWindows.count, 2)

        let footer = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: usage,
            elapsedSeconds: 18.4,
            showReplyTiming: true,
            extensionSegments: ["7d 41%"],
            now: now
        ))
        XCTAssertTrue(footer.contains("gpt-5.4"), footer)
        XCTAssertTrue(footer.contains("ctx 12%"), footer)
        XCTAssertFalse(footer.contains("(31.5k/272k)"), "ctx footer must omit (used/window) counts: \(footer)")
        XCTAssertTrue(footer.contains("5h 35% (3h25m)"), footer)
        XCTAssertFalse(footer.contains("82%"), "Expired quota window must be omitted: \(footer)")
        XCTAssertTrue(footer.contains("⏱ 18s"), footer)
        XCTAssertTrue(footer.contains("7d 41%"), footer)
    }

    // MARK: - Extension Script Parsing & Cache

    func testFooterExtensionParserHandlesJSONLinesLimitsAndControlChars() {
        let jsonOut = """
        {"segments": ["  5h 20%\\n\\t ", "7d 65% (2d4h)", "", "three", "four", "five-dropped"]}
        """
        XCTAssertEqual(
            FeishuCardFooterExtensionConfig.parseOutput(jsonOut),
            ["5h 20%", "7d 65% (2d4h)", "three", "four"]
        )

        let longLine = String(repeating: "a", count: 60)
        let plainOut = "line one\u{07}\n\n\(longLine)\n"
        let parsedPlain = FeishuCardFooterExtensionConfig.parseOutput(plainOut)
        XCTAssertEqual(parsedPlain.count, 2)
        XCTAssertEqual(parsedPlain[0], "line one")
        XCTAssertEqual(parsedPlain[1].count, FeishuCardFooterExtensionConfig.maxSegmentChars)
        XCTAssertTrue(parsedPlain[1].hasSuffix("…"))

        XCTAssertNil(FeishuCardFooterExtensionConfig(command: "   "))
        let clampedLow = FeishuCardFooterExtensionConfig(command: "echo hi", refreshSeconds: 1)
        XCTAssertEqual(clampedLow?.refreshSeconds, FeishuCardFooterExtensionConfig.minRefreshSeconds)
        let clampedHigh = FeishuCardFooterExtensionConfig(command: "echo hi", refreshSeconds: 99_999)
        XCTAssertEqual(clampedHigh?.refreshSeconds, FeishuCardFooterExtensionConfig.maxRefreshSeconds)
    }

    @MainActor
    func testFooterExtensionCacheNonBlockingRefreshRetainsOnErrorAndExpiresAfterStaleTTL() async {
        var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
        struct State: Sendable {
            var nextOutput: String? = #"{"segments":["7d 12%"]}"#
            var callCount = 0
        }
        let state = OSAllocatedUnfairLock(initialState: State())

        let cache = FeishuCardFooterExtensionCache { _, _ in
            state.withLock { s in
                s.callCount += 1
                return s.nextOutput
            }
        }
        cache.now = { fakeNow }
        cache.staleTTL = 600

        let config = FeishuCardFooterExtensionConfig(command: "fake-script", refreshSeconds: 60)!
        let context = FeishuCardFooterContext(appID: "cli_test", agentName: "Claude")

        let refreshedExpectation = expectation(description: "background refresh completed")
        // Initial read returns empty synchronously without blocking and schedules background refresh.
        let initial = cache.cachedSegments(config: config, context: context) {
            refreshedExpectation.fulfill()
        }
        XCTAssertEqual(initial, [])
        await fulfillment(of: [refreshedExpectation], timeout: 2.0)
        XCTAssertEqual(state.withLock { $0.callCount }, 1)

        // Subsequent read within refresh window returns cached value without invoking runner again.
        fakeNow = fakeNow.addingTimeInterval(30)
        XCTAssertEqual(cache.cachedSegments(config: config, context: context), ["7d 12%"])
        XCTAssertEqual(state.withLock { $0.callCount }, 1)

        // Refresh window elapses and script fails -> retains last good value within stale TTL.
        fakeNow = fakeNow.addingTimeInterval(40)
        state.withLock { $0.nextOutput = nil }
        XCTAssertEqual(cache.cachedSegments(config: config, context: context), ["7d 12%"])
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(state.withLock { $0.callCount }, 2)
        XCTAssertEqual(cache.cachedSegments(config: config, context: context), ["7d 12%"])

        // Past stale TTL -> silently drops stale value.
        fakeNow = fakeNow.addingTimeInterval(650)
        XCTAssertEqual(cache.cachedSegments(config: config, context: context), [])
    }

    @MainActor
    func testFooterExtensionRunnerExecutesShellWithCompatibilityEnvVars() async throws {
        let cache = FeishuCardFooterExtensionCache()
        let config = try XCTUnwrap(FeishuCardFooterExtensionConfig(
            command: #"printf '{"segments":["%s","%s"]}' "$BOTMUX_CLI_ID" "$FUGUE_FEISHU_APP_ID""#,
            refreshSeconds: 60
        ))
        let context = FeishuCardFooterContext(
            appID: "cli_env_check",
            agentName: "Codex",
            workspaceName: "Demo",
            workingDirectory: "/tmp"
        )
        let segments = await cache.refreshNow(config: config, context: context)
        XCTAssertEqual(segments, ["codex", "cli_env_check"])
    }

    // MARK: - Preferences, Signature Compatibility & Card Rendering

    func testPreferencesCodableRoundTripAndLegacyDefaults() throws {
        var prefs = FeishuBridgePreferences.standard
        prefs.cardFooterExtensionCommand = "~/.botmux/scripts/codex-limits.sh"
        prefs.cardFooterExtensionRefreshSeconds = 120

        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: data)
        XCTAssertEqual(decoded.cardFooterExtensionCommand, "~/.botmux/scripts/codex-limits.sh")
        XCTAssertEqual(decoded.cardFooterExtensionRefreshSeconds, 120)

        // Legacy payload without footer fields must default cleanly to empty / 60.
        let legacyJSON = #"{"format":"\#(FeishuBridgePreferences.standard.format)","enabled":true,"appID":"cli_legacy"}"#.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyJSON)
        XCTAssertEqual(legacy.cardFooterExtensionCommand, "")
        XCTAssertEqual(legacy.cardFooterExtensionRefreshSeconds, 60)

        // Usage and reply timing were switches (`showCardUsage`, `showReplyTiming`): a payload
        // that stored them, either way, reads as one without them.
        let oldJSON = #"{"format":"\#(FeishuBridgePreferences.standard.format)","enabled":true,"appID":"cli_legacy","showCardUsage":false,"showReplyTiming":false,"cardFooterExtensionRefreshSeconds":30}"#.data(using: .utf8)!
        let old = try JSONDecoder().decode(FeishuBridgePreferences.self, from: oldJSON)
        XCTAssertEqual(old.cardFooterExtensionRefreshSeconds, 30)
        var expected = legacy
        expected.cardFooterExtensionRefreshSeconds = 30
        XCTAssertEqual(old, expected)
    }

    @MainActor
    func testSegmentPayloadSignaturePreservesNineFieldFormatAndParsesPendingPromptCleanly() {
        let sigNoFooter = FeishuTopicStore.segmentPayloadSignature(
            agentName: "Claude",
            tabTitle: "Repo",
            displayPath: "~/repo",
            activityState: .idle,
            terminalText: "Done.",
            segmentIndex: 1,
            isSealed: false,
            pendingPrompt: "fix bug",
            blockID: "blk-1",
            allowInboundControl: true,
            mentionOpenID: "ou_123",
            footer: nil
        )
        let sigWithFooter = FeishuTopicStore.segmentPayloadSignature(
            agentName: "Claude",
            tabTitle: "Repo",
            displayPath: "~/repo",
            activityState: .idle,
            terminalText: "Done.",
            segmentIndex: 1,
            isSealed: false,
            pendingPrompt: "fix bug",
            blockID: "blk-1",
            allowInboundControl: true,
            mentionOpenID: "ou_123",
            footer: "claude-sonnet-4-6 · ctx 23% · ⏱ 4.2s"
        )
        XCTAssertNotEqual(sigNoFooter, sigWithFooter)
        XCTAssertEqual(sigNoFooter.components(separatedBy: "\u{1F}").count, 9)
        XCTAssertEqual(sigWithFooter.components(separatedBy: "\u{1F}").count, 9)

        let parsed = FeishuTopicStore.parseSegmentPayloadSignature(sigWithFooter)
        XCTAssertEqual(parsed?.segmentIndex, 1)
        XCTAssertEqual(parsed?.pendingPrompt, "fix bug")
        XCTAssertEqual(parsed?.mentionOpenID, "ou_123")
        XCTAssertEqual(parsed?.terminalText, "Done.")
    }

    func testTerminalSegmentCardIncludesGrey50FooterAndPreservesItUnderBudget() throws {
        let footerText = "gpt-5.4 · ctx 12% (31.5k/272k) · 5h 35% (3h25m) · ⏱ 18s"
        let cardData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
            agentName: "Codex",
            tabTitle: "Fugue",
            displayPath: "~/Fugue",
            activityState: .idle,
            terminalText: "All checks green.",
            segmentIndex: 1,
            isSealed: false,
            footer: footerText
        )
        let jsonString = try XCTUnwrap(String(data: cardData, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("grey-50"), "Footer context band should use grey-50 style")
        XCTAssertTrue(jsonString.contains("gpt-5.4"), "Footer model should appear in card JSON")
        XCTAssertTrue(jsonString.contains("5h 35% (3h25m)"), "Footer quota should appear in card JSON")
        XCTAssertTrue(jsonString.contains("⏱ 18s"), "Footer elapsed timing should appear in card JSON")
    }

    @MainActor
    func testSyncEngineAttachesUsageTimingAndScriptFooterOnFinishedCard() async throws {
        let suiteName = TestDefaults.name("fugue.tests.cardfooter.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Usage and reply timing are always shown, also for a user whose earlier build stored
        // both switches off.
        defaults.set(
            Data(#"{"format":"\#(FeishuBridgePreferences.standard.format)","showCardUsage":false,"showReplyTiming":false}"#.utf8),
            forKey: FeishuBridgePreferences.defaultsKey)

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex")
        ))
        pane.title = "codex"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        var prefs = FeishuBridgePreferences.load(defaults)
        prefs.enabled = true
        prefs.appID = "cli_footer_test"
        prefs.appSecret = "sec_footer_test"
        prefs.targetID = "ou_owner_footer"
        prefs.ownerOpenID = "ou_owner_footer"
        prefs.cardFooterExtensionCommand = "mock-footer-cmd"
        prefs.cardFooterExtensionRefreshSeconds = 60
        coordinator.setPreferences(prefs)

        coordinator.syncEngine.cardFooterCache.runner = { (_: String, _: [String: String]) in
            #"{"segments":["7d 28% (4d2h)"]}"#
        }
        // Pre-populate cache deterministically so first sync has script segments ready.
        let extConfig = try XCTUnwrap(FeishuCardFooterExtensionConfig(command: "mock-footer-cmd", refreshSeconds: 60))
        _ = await coordinator.syncEngine.cardFooterCache.refreshNow(
            config: extConfig,
            context: FeishuCardFooterContext(appID: "cli_footer_test", agentName: "Codex")
        )

        var simulatedScreen = "› summarize changes\nWorking on it..."
        coordinator.syncEngine.terminalCaptureProvider = { (_: TerminalPane) in simulatedScreen }
        coordinator.syncEngine.idleCompletionSettleInterval = 0
        coordinator.syncEngine.transcriptExtractorProvider = { (_: TerminalPane) in
            let usage = AgentUsageSnapshot(
                model: "gpt-5.4",
                inputTokens: 15_000,
                outputTokens: 900,
                contextUsedTokens: 15_900,
                contextWindowTokens: 200_000,
                quotaWindows: [
                    AgentQuotaWindow(windowMinutes: 300, usedPercent: 25, resetsAt: Date().addingTimeInterval(7_200))
                ],
                turnDurationSeconds: 12.4
            )
            let transcript = FeishuTrackATranscript(
                userPrompt: "summarize changes",
                assistantMarkdown: "Done summarizing.",
                thinkingPreview: nil,
                recentTools: [],
                narrationSteps: [],
                totalToolCount: 0,
                turnState: .completed,
                usage: usage
            )
            return (transcript, Date())
        }

        // First bind & sync as an active turn, then complete.
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        var binding = try XCTUnwrap(coordinator.topicStore.binding(for: pane.id))
        binding.pendingCompletionNotifyOpenID = "ou_owner_footer"
        binding.pendingTurnStartedAt = Date().addingTimeInterval(-12.4)
        binding.hasObservedTurnWorkingOrOutput = true
        coordinator.topicStore.setBinding(binding, for: pane.id)

        simulatedScreen = "› summarize changes\nDone summarizing."
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)

        let allPayloads = mockMessaging.repliedCards.map(\.data) + mockMessaging.patchedCards.map(\.data)
        let renderedTexts = allPayloads.compactMap { String(data: $0, encoding: .utf8) }
        let matched = renderedTexts.last { text in
            text.contains("gpt-5.4") && text.contains("ctx 8%") && text.contains("7d 28% (4d2h)") && text.contains("⏱ ")
        }
        XCTAssertNotNil(matched, "Expected final Feishu card to include usage, quota, custom extension, and timing footer. Payloads: \(renderedTexts)")
    }

    func testReduceStepPreservesUsageAndQuotaAcrossClaudeCodexAndAntigravity() throws {
        // Claude: reduceStep must keep model, usage, and system turn_duration.durationMs.
        let claudeAdapter = ClaudeAgentAdapter()
        let claudeRaw: [[String: Any]] = [
            ["type": "user", "message": ["content": "hello"]],
            [
                "type": "assistant",
                "message": [
                    "model": "claude-opus-4-6-20260101",
                    "stop_reason": "end_turn",
                    "usage": [
                        "input_tokens": 1_200,
                        "cache_read_input_tokens": 58_800,
                        "cache_creation_input_tokens": 0,
                        "output_tokens": 600
                    ],
                    "content": [["type": "text", "text": "hi there"]]
                ]
            ],
            ["type": "system", "subtype": "turn_duration", "durationMs": 4_200]
        ]
        let claudeReduced = claudeRaw.compactMap { claudeAdapter.reduceStep($0) }
        let claudeSummary = try XCTUnwrap(claudeAdapter.summarizeLatestTurn(claudeReduced, fileAgeSeconds: 1))
        XCTAssertEqual(claudeSummary.usage?.model, "claude-opus-4-6-20260101")
        XCTAssertEqual(claudeSummary.usage?.contextUsedTokens, 60_000)
        XCTAssertNil(claudeSummary.usage?.contextWindowTokens)
        XCTAssertEqual(claudeSummary.usage?.turnDurationSeconds ?? 0, 4.2, accuracy: 0.01)

        // Codex: reduceStep must keep turn_context.model and event_msg.token_count (info + rate_limits).
        let codexAdapter = CodexAgentAdapter(agent: .codex)
        let futureReset = Date().timeIntervalSince1970 + 7_200
        let codexRaw: [[String: Any]] = [
            ["type": "turn_context", "payload": ["model": "gpt-5.4"]],
            ["type": "event_msg", "payload": ["type": "user_message", "message": "check"]],
            [
                "type": "event_msg",
                "payload": [
                    "type": "token_count",
                    "info": [
                        "last_token_usage": [
                            "input_tokens": 20_000,
                            "cached_input_tokens": 10_000,
                            "output_tokens": 1_000,
                            "total_tokens": 21_000
                        ],
                        "model_context_window": 200_000
                    ],
                    "rate_limits": [
                        "primary": ["used_percent": 15.0, "window_minutes": 300, "resets_at": futureReset],
                        "secondary": ["used_percent": 22.0, "window_minutes": 10_080, "resets_at": futureReset + 86_400]
                    ]
                ]
            ],
            ["type": "event_msg", "payload": ["type": "agent_message", "message": "all good"]],
            ["type": "event_msg", "payload": ["type": "task_complete"]]
        ]
        let codexReduced = codexRaw.compactMap { codexAdapter.reduceStep($0) }
        let codexSummary = try XCTUnwrap(codexAdapter.summarizeLatestTurn(codexReduced, fileAgeSeconds: 1))
        XCTAssertEqual(codexSummary.usage?.model, "gpt-5.4")
        XCTAssertEqual(codexSummary.usage?.contextPercent, 11)
        XCTAssertEqual(codexSummary.usage?.quotaWindows.count, 2)
        XCTAssertEqual(codexSummary.usage?.quotaWindows.first?.usedPercent, 15)

        // Antigravity: reduceStep must keep model & token counts and summarizeLatestTurn must populate usage.
        let agyAdapter = AntigravityAgentAdapter()
        let agyRaw: [[String: Any]] = [
            ["step_index": 1, "type": "USER_INPUT", "content": "<USER_REQUEST>explain</USER_REQUEST>"],
            [
                "step_index": 2,
                "type": "PLANNER_RESPONSE",
                "model": "gemini-4-neon-xhigh",
                "input_tokens": 2_500,
                "cache_read_tokens": 160_000,
                "output_tokens": 1_200,
                "content": "Here is the explanation."
            ]
        ]
        let agyReduced = agyRaw.compactMap { agyAdapter.reduceStep($0) }
        let agySummary = try XCTUnwrap(agyAdapter.summarizeLatestTurn(agyReduced, fileAgeSeconds: 1))
        XCTAssertEqual(agySummary.usage?.model, "gemini-4-neon-xhigh")
        XCTAssertEqual(agySummary.usage?.inputTokens, 162_500)
        XCTAssertEqual(agySummary.usage?.cacheReadTokens, 160_000)
        XCTAssertEqual(agySummary.usage?.outputTokens, 1_200)

        // When extension script already supplies `ctx ...`, omit redundant `in/out` fallback.
        let footerWithExtCtx = FeishuCardFooterFormatter.buildFooter(
            usage: agySummary.usage,
            elapsedSeconds: 5.5,
            showReplyTiming: true,
            extensionSegments: ["ctx 17%", "5h 4% (3h10m)"]
        )
        XCTAssertEqual(footerWithExtCtx, "gemini-4-neon-xhigh · ⏱ 5.5s · ctx 17% · 5h 4% (3h10m)")
    }

    @MainActor
    func testFooterExtensionCacheIsolatesAgentsAndSessionsUnderSameBotAppID() async throws {
        let cache = FeishuCardFooterExtensionCache { _, env in
            let agent = env["FUGUE_FEISHU_AGENT"] ?? ""
            let sid = env["FUGUE_FEISHU_SESSION_ID"] ?? ""
            return "\(agent)|\(sid)"
        }
        let config = try XCTUnwrap(FeishuCardFooterExtensionConfig(command: "quota-script", refreshSeconds: 60))
        let claudeCtx = FeishuCardFooterContext(appID: "cli_shared", agentName: "Claude Code", sessionID: "sess-a")
        let agyCtx = FeishuCardFooterContext(appID: "cli_shared", agentName: "Antigravity", sessionID: "conv-b")

        let claudeSegs = await cache.refreshNow(config: config, context: claudeCtx)
        let agySegs = await cache.refreshNow(config: config, context: agyCtx)
        XCTAssertEqual(claudeSegs, ["Claude Code|sess-a"])
        XCTAssertEqual(agySegs, ["Antigravity|conv-b"])
        XCTAssertEqual(cache.cachedSegments(config: config, context: claudeCtx), ["Claude Code|sess-a"])
        XCTAssertEqual(cache.cachedSegments(config: config, context: agyCtx), ["Antigravity|conv-b"])
    }

    @MainActor
    func testFooterExtensionExportsTurnMetadataAndRefreshesOnContextChange() async throws {
        var fakeNow = Date(timeIntervalSince1970: 1_800_000_000)
        struct Counter: Sendable { var calls = 0 }
        let counter = OSAllocatedUnfairLock(initialState: Counter())

        let cache = FeishuCardFooterExtensionCache { _, env in
            counter.withLock { $0.calls += 1 }
            let model = env["FUGUE_FEISHU_MODEL"] ?? ""
            let ctx = env["FUGUE_FEISHU_CTX_PCT"] ?? ""
            let sec = env["FUGUE_FEISHU_ELAPSED_SEC"] ?? ""
            return "\(model) \(ctx)% \(sec)s"
        }
        cache.now = { fakeNow }

        let config = try XCTUnwrap(FeishuCardFooterExtensionConfig(command: "custom-footer", refreshSeconds: 60))
        let turn1Ctx = FeishuCardFooterContext(
            appID: "cli_ext",
            agentName: "Claude Code",
            sessionID: "sess-1",
            model: "claude-opus-5-5",
            contextPercent: 22,
            elapsedSeconds: 4.5
        )
        let first = await cache.refreshNow(config: config, context: turn1Ctx)
        XCTAssertEqual(first, ["claude-opus-5-5 22% 4.5s"])
        XCTAssertEqual(counter.withLock { $0.calls }, 1)

        // Same context within refreshSeconds -> stays cached without re-running script.
        fakeNow = fakeNow.addingTimeInterval(5)
        XCTAssertEqual(cache.cachedSegments(config: config, context: turn1Ctx), ["claude-opus-5-5 22% 4.5s"])
        XCTAssertEqual(counter.withLock { $0.calls }, 1)

        // New completed turn metadata (ctx & elapsed changed) within 60s -> refreshes asynchronously under same cache key.
        let refreshedExp = expectation(description: "context-change refresh")
        let turn2Ctx = FeishuCardFooterContext(
            appID: "cli_ext",
            agentName: "Claude Code",
            sessionID: "sess-1",
            model: "claude-opus-5-5",
            contextPercent: 28,
            elapsedSeconds: 9.2
        )
        fakeNow = fakeNow.addingTimeInterval(5)
        _ = cache.cachedSegments(config: config, context: turn2Ctx) {
            refreshedExp.fulfill()
        }
        await fulfillment(of: [refreshedExp], timeout: 2.0)
        XCTAssertEqual(counter.withLock { $0.calls }, 2)
        XCTAssertEqual(cache.cachedSegments(config: config, context: turn2Ctx), ["claude-opus-5-5 28% 9.2s"])
    }

    // MARK: - Local StatusLine Snapshots (Claude Code & Antigravity)

    func testStatuslineSnapshotParsesClaudePayloadAndPrunesExpiredWindows() throws {
        let nowMs: Int64 = 1_800_000_000_000
        let future5hSec = Double(nowMs / 1000 + 3 * 3600 + 28 * 60)
        let past7dSec = Double(nowMs / 1000 - 120)
        let raw: [String: Any] = [
            "session_id": "claude-sess-42",
            "transcript_path": "/tmp/claude.jsonl",
            "model": ["id": "claude-opus-5-5", "display_name": "Opus 5.5"],
            "context_window": [
                "used_percentage": 18.7,
                "context_window_size": 1_000_000
            ],
            "rate_limits": [
                "five_hour": ["used_percentage": 1.2, "resets_at": future5hSec],
                "seven_day": ["used_percentage": 95.0, "resets_at": past7dSec]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: raw)
        let snap = try XCTUnwrap(AgentStatuslineSnapshot.parse(data: data, agentHint: "claude", nowMs: nowMs))
        XCTAssertEqual(snap.agent, "claude")
        XCTAssertEqual(snap.model, "claude-opus-5-5")
        XCTAssertEqual(snap.sessionID, "claude-sess-42")
        XCTAssertEqual(snap.contextPercent ?? -1, 18.7, accuracy: 0.001)
        XCTAssertEqual(snap.contextWindowTokens, 1_000_000)
        XCTAssertEqual(snap.fiveHour?.windowMinutes, 300)
        XCTAssertEqual(snap.fiveHour?.usedPercent ?? -1, 1.2, accuracy: 0.001)
        XCTAssertEqual(snap.sevenDay?.windowMinutes, 10_080)

        let pruned = snap.pruningExpiredWindows(nowMs: nowMs)
        XCTAssertNotNil(pruned.fiveHour)
        XCTAssertNil(pruned.sevenDay, "Expired 7d window must be pruned")
    }

    func testStatuslineSnapshotParsesAntigravityPayloadWithZeroWindowGuardAndQuotaRouting() throws {
        let nowMs: Int64 = 1_800_000_000_000

        // Startup/resume placeholder: context_window_size == 0 must ignore placeholder 0%.
        let startupPayload: [String: Any] = [
            "product": "antigravity",
            "model": ["id": "gemini-4-neon-xhigh", "display_name": "Gemini 4 Neon (XHigh)"],
            "context_window": ["used_percentage": 0, "context_window_size": 0]
        ]
        let startupSnap = try XCTUnwrap(AgentStatuslineSnapshot.parse(
            data: try JSONSerialization.data(withJSONObject: startupPayload),
            agentHint: "agy",
            nowMs: nowMs
        ))
        XCTAssertNil(startupSnap.contextPercent, "Agy startup placeholder 0% with window_size=0 must be ignored")
        XCTAssertNil(startupSnap.contextWindowTokens)
        XCTAssertNil(startupSnap.sessionID)

        // Orchestrator (Argon) routed to gemini-argon-5h, ignoring disabled and mismatched variants.
        let argonPayload: [String: Any] = [
            "product": "antigravity",
            "model": ["id": "gemini-pro-orchestrator-g1-pro", "display_name": "Orchestrator (Argon)"],
            "context_window": ["used_percentage": 24.4, "context_window_size": 1_000_000],
            "quota": [
                "gemini-argon-5h": ["remaining_fraction": 0.79, "reset_in_seconds": 3_600],
                "gemini-neon-5h": ["remaining_fraction": 0.10, "reset_in_seconds": 3_600],
                "gemini-weekly": ["remaining_fraction": 0.85, "reset_time": "2027-01-20T00:00:00Z"],
                "3p-5h": ["remaining_fraction": 0.05, "disabled": true]
            ]
        ]
        let argonSnap = try XCTUnwrap(AgentStatuslineSnapshot.parse(
            data: try JSONSerialization.data(withJSONObject: argonPayload),
            agentHint: "agy",
            nowMs: nowMs
        ))
        XCTAssertEqual(argonSnap.contextPercent ?? -1, 24.4, accuracy: 0.001)
        XCTAssertEqual(argonSnap.contextWindowTokens, 1_000_000)
        XCTAssertEqual(argonSnap.fiveHour?.usedPercent ?? -1, 21.0, accuracy: 0.001)
        XCTAssertEqual(argonSnap.fiveHour?.resetRelative, true)
        XCTAssertEqual(argonSnap.sevenDay?.usedPercent ?? -1, 15.0, accuracy: 0.001)
        XCTAssertEqual(argonSnap.sevenDay?.resetRelative, false)

        // 3P Claude model inside Agy selects 3p/claude bucket and never falls back into Gemini buckets.
        let thirdPartyPayload: [String: Any] = [
            "product": "antigravity",
            "model": ["id": "claude-opus-5-5", "display_name": "Claude Opus 5.5"],
            "context_window": ["used_percentage": 31, "context_window_size": 1_000_000],
            "quota": [
                "gemini-5h": ["remaining_fraction": 0.1],
                "3p-5h": ["remaining_fraction": 0.92, "reset_in_seconds": 7_200],
                "3p-weekly": ["remaining_fraction": 0.0, "reset_in_seconds": 0]
            ]
        ]
        let thirdPartySnap = try XCTUnwrap(AgentStatuslineSnapshot.parse(
            data: try JSONSerialization.data(withJSONObject: thirdPartyPayload),
            agentHint: "agy",
            nowMs: nowMs
        ))
        XCTAssertEqual(thirdPartySnap.fiveHour?.usedPercent ?? -1, 8.0, accuracy: 0.001)
        let thirdPartyPruned = thirdPartySnap.pruningExpiredWindows(nowMs: nowMs)
        XCTAssertNotNil(thirdPartyPruned.fiveHour)
        XCTAssertNil(thirdPartyPruned.sevenDay, "reset_in_seconds <= 0 must expire immediately instead of lingering")

        // Fail-closed across mismatched Gemini codename variants (Neon must not pick Argon).
        let neonMismatchPayload: [String: Any] = [
            "product": "antigravity",
            "model": ["id": "gemini-4-neon-xhigh"],
            "quota": ["gemini-argon-5h": ["remaining_fraction": 0.5, "reset_in_seconds": 3_600]]
        ]
        let neonSnap = try XCTUnwrap(AgentStatuslineSnapshot.parse(
            data: try JSONSerialization.data(withJSONObject: neonMismatchPayload),
            agentHint: "agy",
            nowMs: nowMs
        ))
        XCTAssertNil(neonSnap.fiveHour)
    }

    func testStatuslineStoreDedupeRelativeResetJitterAndStatCache() throws {
        let baseDir = URL(fileURLWithPath: "/tmp/fugue-statusline-store-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: baseDir) }

        let paneKey = UUID().uuidString.lowercased()
        let t0: Int64 = 1_800_000_000_000
        let snap1 = AgentStatuslineSnapshot(
            agent: "agy",
            contextPercent: 20,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 10, resetsAtMs: t0 + 3_600_000, resetRelative: true),
            model: "gemini-4-neon-xhigh",
            timestampMs: t0
        )
        XCTAssertTrue(try AgentStatuslineStore.writeIfChanged(snap1, paneKey: paneKey, baseDirectory: baseDir))

        // Identical content 10s later with ±500ms jitter on relative reset -> deduped (skipped).
        let snap2 = AgentStatuslineSnapshot(
            agent: "agy",
            contextPercent: 20,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 10, resetsAtMs: t0 + 3_600_500, resetRelative: true),
            model: "gemini-4-neon-xhigh",
            timestampMs: t0 + 10_000
        )
        XCTAssertFalse(try AgentStatuslineStore.writeIfChanged(snap2, paneKey: paneKey, baseDirectory: baseDir))

        // Context changed -> writes immediately.
        let snap3 = AgentStatuslineSnapshot(
            agent: "agy",
            contextPercent: 25,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 10, resetsAtMs: t0 + 3_600_000, resetRelative: true),
            model: "gemini-4-neon-xhigh",
            timestampMs: t0 + 12_000
        )
        XCTAssertTrue(try AgentStatuslineStore.writeIfChanged(snap3, paneKey: paneKey, baseDirectory: baseDir))

        let cache = AgentStatuslineCache()
        let fresh = try XCTUnwrap(cache.readFresh(paneKey: paneKey, baseDirectory: baseDir, nowMs: t0 + 20_000))
        XCTAssertEqual(fresh.contextPercent, 25)

        // Past 10-minute staleness TTL -> omitted.
        XCTAssertNil(cache.readFresh(paneKey: paneKey, baseDirectory: baseDir, nowMs: t0 + 12_000 + AgentStatuslineSnapshot.staleTTLMs + 1))

        // Removal clears snapshot cleanly.
        AgentStatuslineStore.remove(paneKey: paneKey, baseDirectory: baseDir, removeDirectory: true)
        XCTAssertNil(cache.readFresh(paneKey: paneKey, baseDirectory: baseDir, nowMs: t0 + 20_000))
    }

    func testStatuslineCommandPersistsLocallyAndChainsOriginalCommand() throws {
        let baseDir = URL(fileURLWithPath: "/tmp/fugue-statusline-cmd-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: baseDir) }

        let paneID = UUID()
        let payload = Data(#"{"session_id":"s-1","model":{"id":"claude-opus-5-5"},"context_window":{"used_percentage":19,"context_window_size":1000000}}"#.utf8)
        let markerFile = baseDir.appendingPathComponent("chained-stdin.json")
        let chainScript = "cat > '\(markerFile.path)' && exit 7"
        let chainB64 = AgentStatuslineCommand.encodeBase64UTF8(chainScript)

        // Inside Fugue (`FUGUE_PANE` set): writes snapshot AND chains raw stdin + exit code.
        let exitCode = AgentStatuslineCommand.run(
            arguments: ["--agent", "claude", "--dir", baseDir.path, "--chain-b64", chainB64],
            environment: ["FUGUE_PANE": "block:" + paneID.uuidString, "PATH": "/usr/bin:/bin"],
            stdinData: payload,
            nowMs: 1_800_000_000_000
        )
        XCTAssertEqual(exitCode, 7)
        XCTAssertEqual(try Data(contentsOf: markerFile), payload, "Chained command must receive exact raw stdin bytes")

        let persisted = try XCTUnwrap(AgentStatuslineStore.readRaw(paneKey: paneID.uuidString.lowercased(), baseDirectory: baseDir))
        XCTAssertEqual(persisted.contextPercent, 19)
        XCTAssertEqual(persisted.contextWindowTokens, 1_000_000)
        XCTAssertEqual(persisted.model, "claude-opus-5-5")

        // Outside Fugue (`FUGUE_PANE` unset): writes no new snapshot, still forwards chain.
        let otherDir = baseDir.appendingPathComponent("outside", isDirectory: true)
        let outsideExit = AgentStatuslineCommand.run(
            arguments: ["--agent", "claude", "--dir", otherDir.path, "--chain-b64", AgentStatuslineCommand.encodeBase64UTF8("true")],
            environment: ["PATH": "/usr/bin:/bin"],
            stdinData: payload,
            nowMs: 1_800_000_000_000
        )
        XCTAssertEqual(outsideExit, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherDir.path))
    }

    @MainActor
    func testSyncEngineMergesLocalStatuslineSnapshotDeduplicatesExtensionAndCleansOnClose() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let reset5h = nowMs + (3 * 3600 + 28 * 60) * 1000
        let reset7d = nowMs + (4 * 86_400 + 17 * 3600) * 1000

        // Unit-test mergeUsage guards (happy path, session mismatch, model family mismatch, Agy display-name match).
        let baseClaude = AgentUsageSnapshot(
            model: "claude-opus-5-5",
            inputTokens: 1_200,
            outputTokens: 640,
            cacheReadTokens: 185_800,
            contextUsedTokens: 187_000,
            contextWindowTokens: nil,
            turnDurationSeconds: 1.4
        )
        let claudeSnap = AgentStatuslineSnapshot(
            agent: "claude",
            contextPercent: 18.7,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 1.0, resetsAtMs: reset5h),
            sevenDay: AgentStatuslineQuotaWindow(windowMinutes: 10_080, usedPercent: 5.0, resetsAtMs: reset7d),
            model: "claude-opus-5-5",
            sessionID: "sess-a",
            timestampMs: nowMs - 2_000
        )

        let merged = try XCTUnwrap(FeishuBridgeSyncEngine.mergeUsage(
            baseClaude,
            withStatusline: claudeSnap,
            agent: .claude,
            activeSessionID: "sess-a",
            now: now
        ))
        XCTAssertEqual(merged.contextPercent, 19)
        XCTAssertEqual(merged.contextWindowTokens, 1_000_000)
        XCTAssertEqual(merged.quotaWindows.count, 2)

        let footerNoExt = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: merged,
            elapsedSeconds: 1.4,
            showReplyTiming: true,
            extensionSegments: [],
            now: now
        ))
        XCTAssertEqual(footerNoExt, "claude-opus-5-5 · ctx 19% · 5h 1% (3h28m) · 7d 5% (4d17h) · ⏱ 1.4s")

        // When user's custom extension already supplies 5h/7d, deduplicate built-in 5h/7d while keeping ctx 19%.
        let footerWithExtQuota = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: merged,
            elapsedSeconds: 1.4,
            showReplyTiming: true,
            extensionSegments: ["5h 1% (3h28m)", "7d 5% (4d17h)"],
            now: now
        ))
        XCTAssertEqual(footerWithExtQuota, "claude-opus-5-5 · ctx 19% · ⏱ 1.4s · 5h 1% (3h28m) · 7d 5% (4d17h)")

        // When extension supplies ctx %, suppress built-in ctx % to prevent duplicates.
        let footerWithExtCtx = try XCTUnwrap(FeishuCardFooterFormatter.buildFooter(
            usage: merged,
            elapsedSeconds: 1.4,
            showReplyTiming: true,
            extensionSegments: ["ctx 20%"],
            now: now
        ))
        XCTAssertEqual(footerWithExtCtx, "claude-opus-5-5 · 5h 1% (3h28m) · 7d 5% (4d17h) · ⏱ 1.4s · ctx 20%")

        // Session ID mismatch (e.g. immediately after /clear) -> ignore stale snapshot.
        let sessionMismatch = FeishuBridgeSyncEngine.mergeUsage(
            baseClaude,
            withStatusline: claudeSnap,
            agent: .claude,
            activeSessionID: "sess-b",
            now: now
        )
        XCTAssertNil(sessionMismatch?.contextPercent)
        XCTAssertTrue(sessionMismatch?.quotaWindows.isEmpty ?? true)

        // Model family mismatch (Sonnet snapshot vs Opus transcript) -> ignore stale snapshot.
        var sonnetSnap = claudeSnap
        sonnetSnap.model = "claude-sonnet-4-6"
        let modelMismatch = FeishuBridgeSyncEngine.mergeUsage(
            baseClaude,
            withStatusline: sonnetSnap,
            agent: .claude,
            activeSessionID: "sess-a",
            now: now
        )
        XCTAssertNil(modelMismatch?.contextPercent)

        // Agy display name compatibility (`Orchestrator (Argon)` <-> `gemini-pro-orchestrator-g1-pro`).
        let baseAgy = AgentUsageSnapshot(model: "gemini-pro-orchestrator-g1-pro", inputTokens: 20_000, outputTokens: 500)
        let agySnap = AgentStatuslineSnapshot(
            agent: "agy",
            contextPercent: 14.2,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 12, resetsAtMs: reset5h),
            model: "Orchestrator (Argon)",
            timestampMs: nowMs - 1_000
        )
        let mergedAgy = try XCTUnwrap(FeishuBridgeSyncEngine.mergeUsage(
            baseAgy,
            withStatusline: agySnap,
            agent: .agy,
            activeSessionID: "",
            now: now
        ))
        XCTAssertEqual(mergedAgy.contextPercent, 14)
        XCTAssertEqual(mergedAgy.quotaWindows.first?.usedPercent, 12)

        // End-to-end sync engine reading real local statusline snapshot file on disk + cleanup on clearPaneState.
        let suiteName = "fugue.tests.statusline.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let statuslineDir = URL(fileURLWithPath: "/tmp/fugue-sync-statusline-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: statuslineDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: statuslineDir) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let liveNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let liveSnap = AgentStatuslineSnapshot(
            agent: "claude",
            contextPercent: 19.0,
            contextWindowTokens: 1_000_000,
            fiveHour: AgentStatuslineQuotaWindow(windowMinutes: 300, usedPercent: 2.0, resetsAtMs: liveNowMs + 7_200_000),
            model: "claude-opus-5-5",
            sessionID: "claude-live-1",
            timestampMs: liveNowMs
        )
        try AgentStatuslineStore.writeAtomic(liveSnap, paneKey: pane.id.uuidString.lowercased(), baseDirectory: statuslineDir)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        coordinator.statuslineDirectoryOverride = statuslineDir
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_statusline_test"
        prefs.appSecret = "sec_statusline_test"
        prefs.targetID = "ou_owner_sl"
        prefs.ownerOpenID = "ou_owner_sl"
        coordinator.setPreferences(prefs)

        var simulatedScreen = "> fix bug\nWorking..."
        coordinator.syncEngine.terminalCaptureProvider = { _ in simulatedScreen }
        coordinator.syncEngine.idleCompletionSettleInterval = 0
        coordinator.syncEngine.sessionIdentityProvider = { _ in "claude:claude-live-1" }
        coordinator.syncEngine.transcriptExtractorProvider = { _ in
            let usage = AgentUsageSnapshot(
                model: "claude-opus-5-5",
                inputTokens: 1_200,
                outputTokens: 640,
                cacheReadTokens: 185_800,
                contextUsedTokens: 187_000,
                contextWindowTokens: nil,
                turnDurationSeconds: 1.4
            )
            let transcript = FeishuTrackATranscript(
                userPrompt: "fix bug",
                assistantMarkdown: "Fixed.",
                turnState: .completed,
                usage: usage
            )
            return (transcript, Date())
        }

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        var binding = try XCTUnwrap(coordinator.topicStore.binding(for: pane.id))
        binding.pendingCompletionNotifyOpenID = "ou_owner_sl"
        binding.pendingTurnStartedAt = Date().addingTimeInterval(-1.4)
        binding.hasObservedTurnWorkingOrOutput = true
        coordinator.topicStore.setBinding(binding, for: pane.id)

        simulatedScreen = "> fix bug\nFixed."
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)

        let payloads = (mockMessaging.repliedCards.map(\.data) + mockMessaging.patchedCards.map(\.data))
            .compactMap { String(data: $0, encoding: .utf8) }
        let matched = payloads.last { text in
            text.contains("claude-opus-5-5") && text.contains("ctx 19%") && text.contains("5h 2%") && !text.contains("/200k")
        }
        XCTAssertNotNil(matched, "Expected card footer to merge local statusLine ctx 19% + 5h 2% without /200k. Payloads: \(payloads)")

        // Pane cleanup must remove its local statusline snapshot directory.
        _ = coordinator.syncEngine.clearPaneState(for: pane.id)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AgentStatuslineStore.paneDirectory(baseDirectory: statuslineDir, paneKey: pane.id.uuidString.lowercased()).path
        ))
    }
}
