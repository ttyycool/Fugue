import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

@MainActor
final class DeckAccountQuotaTests: XCTestCase {
    private let nowMs: Int64 = 1_800_000_000_000

    // MARK: - Dynamic Window Names, Countdown & Updated-Ago Formatting

    func testWindowNamesAreDerivedDynamicallyFromWindowMinutes() {
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 300), "5h")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 10_080), "7d")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 1_440), "1d")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 60), "1h")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 90), "90m")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 15), "15m")
        XCTAssertEqual(DeckQuotaFormatting.windowName(minutes: 0), "1m")
    }

    func testCountdownAndUpdatedAgoFormatting() {
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 2 * 86_400 + 4 * 3_600 + 50), "2d4h")
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 86_400), "1d")
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 3 * 3_600 + 25 * 60), "3h25m")
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 7_200), "2h")
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 12 * 60 + 5), "12m")
        XCTAssertEqual(DeckQuotaFormatting.countdown(remainingSeconds: 20), "<1m")

        XCTAssertEqual(DeckQuotaFormatting.updatedAgo(updatedAtMs: nowMs - 30_000, nowMs: nowMs), "刚刚更新")
        XCTAssertEqual(DeckQuotaFormatting.updatedAgo(updatedAtMs: nowMs - 5 * 60_000, nowMs: nowMs), "更新于 5 分钟前")
        XCTAssertEqual(DeckQuotaFormatting.updatedAgo(updatedAtMs: nowMs - 2 * 3_600_000, nowMs: nowMs), "更新于 2 小时前")
        XCTAssertEqual(DeckQuotaFormatting.updatedAgo(updatedAtMs: nowMs - 2 * 86_400_000, nowMs: nowMs), "更新于 2 天前")
    }

    // MARK: - Parsing Three Sources (Sanitized Fixtures)

    func testParsesCodexAppServerNotificationInCamelAndSnakeCase() throws {
        // ProMax: primary is directly 7d (10080 min), secondary is nil.
        let promaxParams: [String: Any] = [
            "rateLimits": [
                "limitId": "codex",
                "primary": [
                    "usedPercent": 3.5,
                    "windowDurationMins": 10_080,
                    "resetsAt": 1_800_500_000,
                ],
                "secondary": NSNull(),
                "planType": "promax",
                "credits": ["hasCredits": false, "unlimited": false, "balance": "0"],
            ]
        ]
        let promax = try XCTUnwrap(DeckAgentQuotaSnapshot.parseCodexRateLimitsNotification(params: promaxParams, nowMs: nowMs))
        XCTAssertEqual(promax.agent, "codex")
        XCTAssertEqual(promax.source, "codex_app_server")
        XCTAssertEqual(promax.plan_type, "promax")
        XCTAssertEqual(promax.windows.count, 1)
        XCTAssertEqual(promax.windows[0].window_minutes, 10_080)
        XCTAssertEqual(promax.windows[0].resets_at_ms, 1_800_500_000_000)

        let state = DeckQuotaResolver.resolve(agent: .codex, snapshot: promax, serverSupportsQuota: true, nowMs: nowMs)
        guard case .active(.codex, let windows, _, _, let plan, _) = state else {
            return XCTFail("expected active state, got \(state)")
        }
        XCTAssertEqual(plan, "promax")
        XCTAssertEqual(windows.map(\.label), ["7d"], "primary window uses dynamic 7d label, not hardcoded 5h")
        XCTAssertEqual(windows.map(\.roundedPercent), [4])

        // Snake-case + rateLimitsByLimitId fallback.
        let byIDParams: [String: Any] = [
            "rateLimitsByLimitId": [
                "codex": [
                    "primary": ["used_percent": 18.0, "window_minutes": 300, "resets_at": 1_800_010_800],
                    "secondary": ["used_percent": 64.0, "window_minutes": 10_080, "resets_at": 1_800_500_000],
                    "plan_type": "pro",
                ]
            ]
        ]
        let pro = try XCTUnwrap(DeckAgentQuotaSnapshot.parseCodexRateLimitsNotification(params: byIDParams, nowMs: nowMs))
        XCTAssertEqual(pro.windows.count, 2)
        let proState = DeckQuotaResolver.resolve(agent: .codex, snapshot: pro, serverSupportsQuota: true, nowMs: nowMs)
        XCTAssertEqual(proState.tightestActiveWindow?.label, "7d")
        XCTAssertEqual(proState.tightestActiveWindow?.roundedPercent, 64)
    }

    func testDecodesServerQuotaResponseAndChangedEventForAllThreeAgents() throws {
        let json = """
        {
          "supported_agents": ["codex", "claude", "agy"],
          "quotas": {
            "codex": {
              "agent": "codex",
              "source": "codex_rollout",
              "updated_at_ms": 1799999940000,
              "windows": [
                {"id": "primary", "window_minutes": 10080, "used_percent": 12.0, "resets_at_ms": 1800500000000}
              ],
              "plan_type": "promax"
            },
            "claude": {
              "agent": "claude",
              "source": "statusline",
              "updated_at_ms": 1799999970000,
              "windows": [
                {"id": "five_hour", "window_minutes": 300, "used_percent": 6.0, "resets_at_ms": 1800007200000},
                {"id": "seven_day", "window_minutes": 10080, "used_percent": 18.0, "resets_at_ms": 1800400000000}
              ],
              "model": "claude-opus-5-5"
            },
            "agy": {
              "agent": "agy",
              "source": "statusline",
              "updated_at_ms": 1799999980000,
              "windows": [
                {"id": "five_hour", "window_minutes": 300, "used_percent": 5.0, "resets_at_ms": 1800007200000, "reset_relative": true}
              ],
              "buckets": {
                "gemini-neon-5h": {"id": "gemini-neon-5h", "window_minutes": 300, "used_percent": 5.0, "resets_at_ms": 1800007200000, "reset_relative": true},
                "gemini-weekly": {"id": "gemini-weekly", "window_minutes": 10080, "used_percent": 9.0, "resets_at_ms": 1800500000000},
                "3p-5h": {"id": "3p-5h", "window_minutes": 300, "used_percent": 44.0, "resets_at_ms": 1800003600000, "reset_relative": true}
              },
              "model": "gemini-4-neon-xhigh"
            }
          }
        }
        """
        let resp = try JSONDecoder().decode(DeckAgentQuotaResponse.self, from: Data(json.utf8))
        XCTAssertEqual(resp.supported_agents, ["codex", "claude", "agy"])
        XCTAssertEqual(resp.quotas.count, 3)
        XCTAssertEqual(resp.quotas["claude"]?.windows.count, 2)
        XCTAssertEqual(resp.quotas["agy"]?.buckets.count, 3)

        let eventJSON = """
        {
          "agent": "claude",
          "quota": {
            "agent": "claude",
            "source": "statusline",
            "updated_at_ms": 1800000000000,
            "windows": [
              {"id": "five_hour", "window_minutes": 300, "used_percent": 31.0, "resets_at_ms": 1800007200000}
            ]
          }
        }
        """
        let event = try JSONDecoder().decode(DeckAgentQuotaChangedEvent.self, from: Data(eventJSON.utf8))
        XCTAssertEqual(event.agent, "claude")
        XCTAssertEqual(event.quota.windows.first?.roundedPercent, 31)
    }

    // MARK: - Expiry & Dimmed Rules

    func testDimmedStatesForMissingSnapshotExpiredWindowsAndPartialExpiry() throws {
        // 1. Supported agent without snapshot -> dimmed, never fake 0%.
        let missing = DeckQuotaResolver.resolve(agent: .claude, snapshot: nil, serverSupportsQuota: true, nowMs: nowMs)
        XCTAssertEqual(missing, .dimmed(agent: .claude, reason: .noSnapshot))
        XCTAssertEqual(missing.composerDimLabel, "额度 --")
        XCTAssertTrue(missing.pickerDimMessage?.contains("下次对话后更新") == true)
        XCTAssertFalse(missing.tooltipText(nowMs: nowMs).contains("0%"))

        // 1b. The server says why: each reason has words of its own, and only a login that has a
        // plan is promised numbers with the next answer.
        for (said, reason, words) in [
            ("not_connected", DeckQuotaDimReason.notConnected, "设置 › 集成"), ("no_plan", .noPlan, "没有套餐额度"), ("no_reading", .noReading, "下次对话后更新"),
        ] {
            let json = "{\"agent\":\"claude\",\"source\":\"statusline\",\"updated_at_ms\":0,\"unavailable\":\"\(said)\"}"
            let snap = try JSONDecoder().decode(DeckAgentQuotaSnapshot.self, from: Data(json.utf8))
            let state = DeckQuotaResolver.resolve(agent: .claude, snapshot: snap, serverSupportsQuota: true, nowMs: nowMs)
            XCTAssertEqual(state, .dimmed(agent: .claude, reason: reason))
            XCTAssertEqual(state.composerDimLabel, "额度 --")
            for text in [state.pickerDimMessage, state.railSummary(nowMs: nowMs), state.tooltipText(nowMs: nowMs)] {
                XCTAssertTrue(text?.contains(words) == true, "\(said): \(text ?? "")")
                XCTAssertEqual(text?.contains("下次对话"), reason == .noReading, "\(said): \(text ?? "")")
            }
        }

        // 2. Old server without agent_quota.v1 -> dimmed with serverUnsupported.
        let oldServer = DeckQuotaResolver.resolve(agent: .codex, snapshot: nil, serverSupportsQuota: false, nowMs: nowMs)
        XCTAssertEqual(oldServer, .dimmed(agent: .codex, reason: .serverUnsupported))

        // 3. All windows past resets_at_ms -> dimmed (.allExpired), old numbers hidden.
        let allExpiredSnap = DeckAgentQuotaSnapshot(
            agent: "claude",
            source: "statusline",
            updated_at_ms: nowMs - 3_600_000,
            windows: [
                DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 88.0, resets_at_ms: nowMs - 60_000),
                DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 72.0, resets_at_ms: nowMs - 1_000),
            ]
        )
        let expired = DeckQuotaResolver.resolve(agent: .claude, snapshot: allExpiredSnap, serverSupportsQuota: true, nowMs: nowMs)
        XCTAssertEqual(expired, .dimmed(agent: .claude, reason: .allExpired(updatedAtMs: nowMs - 3_600_000)))
        XCTAssertEqual(expired.composerDimLabel, "已重置")
        XCTAssertFalse(expired.tooltipText(nowMs: nowMs).contains("88%"))
        XCTAssertFalse(expired.tooltipText(nowMs: nowMs).contains("72%"))

        // 4. Partial expiry (5h reset, 7d still active): remains active, 5h marked expired, tightest picks 7d.
        let partialSnap = DeckAgentQuotaSnapshot(
            agent: "claude",
            source: "statusline",
            updated_at_ms: nowMs - 600_000,
            windows: [
                DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 91.0, resets_at_ms: nowMs - 1_000),
                DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 24.0, resets_at_ms: nowMs + 86_400_000),
            ]
        )
        let partial = DeckQuotaResolver.resolve(agent: .claude, snapshot: partialSnap, serverSupportsQuota: true, nowMs: nowMs)
        guard case .active(_, let windows, _, _, _, _) = partial else {
            return XCTFail("expected partial active state, got \(partial)")
        }
        XCTAssertEqual(windows.count, 2)
        XCTAssertTrue(windows[0].isExpired, "5h window expired")
        XCTAssertFalse(windows[1].isExpired, "7d window still active")
        XCTAssertEqual(partial.tightestActiveWindow?.label, "7d")
        XCTAssertEqual(partial.tightestActiveWindow?.roundedPercent, 24)
        XCTAssertEqual(partial.composerActiveLabel, "5h 已重置 · 7d 24%")
        XCTAssertFalse(partial.composerActiveLabel?.contains("91%") == true)
        XCTAssertTrue(partial.tooltipText(nowMs: nowMs).contains("5h：已重置"))
        XCTAssertFalse(partial.tooltipText(nowMs: nowMs).contains("91%"))

        // Reverse partial expiry (5h active, 7d reset): keeps 7d visible as reset without stale %.
        let reversePartialSnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs - 600_000,
            buckets: [
                "gemini-5h": DeckQuotaWindowSnapshot(id: "gemini-5h", window_minutes: 300, used_percent: 18.0, resets_at_ms: nowMs + 3_600_000),
                "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 40.0, resets_at_ms: nowMs - 1_000),
            ],
            model: "Gemini Neon (XHigh)"
        )
        let reversePartial = DeckQuotaResolver.resolve(agent: .agy, snapshot: reversePartialSnap, serverSupportsQuota: true, modelHint: "gemini-4-neon Gemini Neon", nowMs: nowMs)
        XCTAssertEqual(reversePartial.composerActiveLabel, "5h 18% · 7d 已重置")
        XCTAssertFalse(reversePartial.composerActiveLabel?.contains("40%") == true)
        XCTAssertTrue(reversePartial.tooltipText(nowMs: nowMs).contains("7d：已重置"))
        XCTAssertFalse(reversePartial.tooltipText(nowMs: nowMs).contains("40%"))

        // 5. Relative window receives 30 s dedupe grace before expiring.
        let relSnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs,
            windows: [
                DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 15.0, resets_at_ms: nowMs + 5_000, reset_relative: true)
            ]
        )
        let stillWithinGrace = DeckQuotaResolver.resolve(agent: .agy, snapshot: relSnap, serverSupportsQuota: true, nowMs: nowMs + 34_999)
        XCTAssertFalse(stillWithinGrace.isDimmed)
        let pastGrace = DeckQuotaResolver.resolve(agent: .agy, snapshot: relSnap, serverSupportsQuota: true, nowMs: nowMs + 35_000)
        XCTAssertTrue(pastGrace.isDimmed)
    }

    // MARK: - Antigravity Multi-Bucket Routing

    func testAntigravityRoutesEachModelToItsOwnQuotaBucket() {
        let snap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs - 120_000,
            windows: [],
            buckets: [
                "gemini-neon-5h": DeckQuotaWindowSnapshot(id: "gemini-neon-5h", window_minutes: 300, used_percent: 5.0, resets_at_ms: nowMs + 7_200_000, reset_relative: true),
                "gemini-argon-5h": DeckQuotaWindowSnapshot(id: "gemini-argon-5h", window_minutes: 300, used_percent: 62.0, resets_at_ms: nowMs + 3_600_000, reset_relative: true),
                "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 11.0, resets_at_ms: nowMs + 400_000_000),
                "3p-5h": DeckQuotaWindowSnapshot(id: "3p-5h", window_minutes: 300, used_percent: 84.0, resets_at_ms: nowMs + 1_800_000, reset_relative: true),
                "3p-weekly": DeckQuotaWindowSnapshot(id: "3p-weekly", window_minutes: 10_080, used_percent: 33.0, resets_at_ms: nowMs + 500_000_000),
            ],
            model: "gemini-4-neon-xhigh"
        )

        // Gemini Neon -> gemini-neon-5h + gemini-weekly
        let neon = DeckQuotaResolver.resolve(agent: .agy, snapshot: snap, serverSupportsQuota: true, modelHint: "gemini-4-neon-xhigh", nowMs: nowMs)
        guard case .active(.agy, let neonWin, let neonLabel, _, _, _) = neon else {
            return XCTFail("expected neon active")
        }
        XCTAssertEqual(neonLabel, "Gemini Neon")
        XCTAssertEqual(neonWin.map(\.roundedPercent), [5, 11])

        // Orchestrator (Argon) -> gemini-argon-5h + gemini-weekly
        let argon = DeckQuotaResolver.resolve(agent: .agy, snapshot: snap, serverSupportsQuota: true, modelHint: "gemini-pro-orchestrator-g1-pro", nowMs: nowMs)
        guard case .active(.agy, let argonWin, let argonLabel, _, _, _) = argon else {
            return XCTFail("expected argon active")
        }
        XCTAssertEqual(argonLabel, "Gemini Argon")
        XCTAssertEqual(argonWin.map(\.roundedPercent), [62, 11])
        XCTAssertEqual(argon.tightestActiveWindow?.roundedPercent, 62)

        // Third-party Claude model inside Antigravity -> 3p-5h + 3p-weekly
        let claudeInAgy = DeckQuotaResolver.resolve(agent: .agy, snapshot: snap, serverSupportsQuota: true, modelHint: "claude-opus-5-5", nowMs: nowMs)
        guard case .active(.agy, let tpWin, let tpLabel, _, _, _) = claudeInAgy else {
            return XCTFail("expected 3p active")
        }
        XCTAssertEqual(tpLabel, "3P")
        XCTAssertEqual(tpWin.map(\.roundedPercent), [84, 33])
        XCTAssertEqual(claudeInAgy.tightestActiveWindow?.roundedPercent, 84)

        // Snapshot with only Gemini buckets must not cross-contaminate a 3P model: dims cleanly.
        let geminiOnly = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs,
            buckets: [
                "gemini-neon-5h": DeckQuotaWindowSnapshot(id: "gemini-neon-5h", window_minutes: 300, used_percent: 5.0, resets_at_ms: nowMs + 7_200_000)
            ]
        )
        let missing3p = DeckQuotaResolver.resolve(agent: .agy, snapshot: geminiOnly, serverSupportsQuota: true, modelHint: "claude-opus-5-5", nowMs: nowMs)
        XCTAssertEqual(missing3p, .dimmed(agent: .agy, reason: .modelBucketUnavailable(modelLabel: "3P", updatedAtMs: nowMs)))
    }

    func testAntigravityOrchestratorSwitchingPlannerUpdatesRoutedQuotaBucket() {
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        let agyCatalog = [
            DeckAppServerModel(id: "gemini-pro-orchestrator-neon", model: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)", isDefault: false),
            DeckAppServerModel(id: "gemini-4-neon", model: "gemini-4-neon", displayName: "Gemini 4 Neon", isDefault: true),
            DeckAppServerModel(id: "claude-opus-5-5", model: "claude-opus-5-5", displayName: "Claude Opus 5.5", isDefault: false),
        ]
        store.discoveredModelsByAgent[.agy] = agyCatalog
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-pro-orchestrator-neon")

        let now = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)
        store.applyAgentQuotaChange(
            hostID: hostID,
            change: DeckAgentQuotaChangedEvent(
                agent: "agy",
                quota: DeckAgentQuotaSnapshot(
                    agent: "agy",
                    source: "statusline",
                    updated_at_ms: nowMs - 60_000,
                    buckets: [
                        "gemini-neon-5h": DeckQuotaWindowSnapshot(id: "gemini-neon-5h", window_minutes: 300, used_percent: 7.0, resets_at_ms: nowMs + 7_200_000),
                        "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 12.0, resets_at_ms: nowMs + 400_000_000),
                        "3p-5h": DeckQuotaWindowSnapshot(id: "3p-5h", window_minutes: 300, used_percent: 78.0, resets_at_ms: nowMs + 3_600_000),
                        "3p-weekly": DeckQuotaWindowSnapshot(id: "3p-weekly", window_minutes: 10_080, used_percent: 45.0, resets_at_ms: nowMs + 400_000_000),
                    ],
                    model: "gemini-4-neon"
                )
            )
        )

        store.selectAntigravityOrchestratorPlanner(modelID: "gemini-4-neon")
        let neonState = store.accountQuotaDisplayState(for: .agy, hostID: hostID, now: now)
        guard case .active(.agy, let neonWin, let neonScope, _, _, _) = neonState else {
            return XCTFail("expected neon bucket for neon planner")
        }
        XCTAssertEqual(neonScope, "Gemini Neon")
        XCTAssertEqual(neonWin.map(\.roundedPercent), [7, 12])

        store.selectAntigravityOrchestratorPlanner(modelID: "claude-opus-5-5")
        let claudeState = store.accountQuotaDisplayState(for: .agy, hostID: hostID, now: now)
        guard case .active(.agy, let tpWin, let tpScope, _, _, _) = claudeState else {
            return XCTFail("expected 3p bucket for claude planner")
        }
        XCTAssertEqual(tpScope, "3P")
        XCTAssertEqual(tpWin.map(\.roundedPercent), [78, 45])
    }

    // MARK: - Unsupported Agents & View Rendering Guarantees

    func testUnsupportedAgentsHaveZeroQuotaUIElements() {
        let store = DeckStore(autoStart: false)
        let unsupported: [DeckAgentPreset] = [.trae, .cursor]

        for agent in unsupported {
            XCTAssertFalse(agent.supportsAccountQuota, "\(agent) must not support account quota")
            store.beginDraft(hostID: DeckHostConfig.localMac.id, cwd: "/tmp", agent: agent)
            XCTAssertEqual(store.accountQuotaDisplayState(for: agent), .unsupported)

            let badgeSize = fittingSize(of: DeckComposerQuotaBadge(store: store, palette: .dark))
            XCTAssertEqual(badgeSize.width, 0, accuracy: 0.5, "\(agent) composer badge must render nothing")
            XCTAssertEqual(badgeSize.height, 0, accuracy: 0.5, "\(agent) composer badge must render nothing")

            let footerSize = fittingSize(of: DeckModelPickerQuotaFooter(store: store, agent: agent, palette: .dark))
            XCTAssertEqual(footerSize.width, 0, accuracy: 0.5, "\(agent) picker footer must render nothing")
            XCTAssertEqual(footerSize.height, 0, accuracy: 0.5, "\(agent) picker footer must render nothing")
        }
    }

    func testSupportedAgentsRenderActiveAndDimmedViewsAndKeepModelPickerSize() {
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .claude)

        // Dimmed state renders visibly (non-zero) for supported agents.
        let dimmedBadge = fittingSize(of: DeckComposerQuotaBadge(store: store, palette: .light))
        XCTAssertGreaterThan(dimmedBadge.width, 20)
        XCTAssertGreaterThan(dimmedBadge.height, 10)
        let dimmedFooter = fittingSize(of: DeckModelPickerQuotaFooter(store: store, agent: .claude, palette: .light))
        XCTAssertGreaterThan(dimmedFooter.height, 15)

        // Inject active quota via event path and verify rendered views and picker fixed geometry.
        store.applyAgentQuotaChange(
            hostID: hostID,
            change: DeckAgentQuotaChangedEvent(
                agent: "claude",
                quota: DeckAgentQuotaSnapshot(
                    agent: "claude",
                    source: "statusline",
                    updated_at_ms: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
                    windows: [
                        DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 12.0, resets_at_ms: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) + 3_600_000),
                        DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 28.0, resets_at_ms: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) + 86_400_000),
                    ]
                )
            )
        )
        let activeBadge = fittingSize(of: DeckComposerQuotaBadge(store: store, palette: .dark))
        XCTAssertGreaterThan(activeBadge.width, 30)
        let activeFooter = fittingSize(of: DeckModelPickerQuotaFooter(store: store, agent: .claude, palette: .dark))
        XCTAssertGreaterThan(activeFooter.height, 40)

        // Model picker keeps its exact fixed dimensions with active quota footer present.
        let pickerSize = fittingSize(of: DeckModelPickerPopover(store: store, palette: .light))
        XCTAssertEqual(pickerSize.width, DeckModelPickerPopover.width, accuracy: 0.5)
        XCTAssertEqual(pickerSize.height, DeckModelPickerPopover.totalHeight, accuracy: 0.5)
    }

    func testStoreHandlesPassiveCodexAppServerNotificationAndIgnoresTrae() {
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id

        // TRAE notification is ignored.
        store.handleAppServerNotification(
            provider: .traex,
            method: "account/rateLimits/updated",
            params: ["rateLimits": ["primary": ["usedPercent": 10.0, "windowDurationMins": 300]]]
        )
        XCTAssertNil(store.agentQuotaByHost[hostID]?[.trae])
        XCTAssertNil(store.agentQuotaByHost[hostID]?[.codex])

        // Codex notification without threadId updates localMac Codex quota.
        store.handleAppServerNotification(
            provider: .codex,
            method: "account/rateLimits/updated",
            params: [
                "rateLimits": [
                    "primary": ["usedPercent": 19.0, "windowDurationMins": 300, "resetsAt": Int64(Date().timeIntervalSince1970) + 7_200],
                    "planType": "pro",
                ]
            ]
        )
        let codex = store.agentQuotaByHost[hostID]?[.codex]
        XCTAssertEqual(codex?.source, "codex_app_server")
        XCTAssertEqual(codex?.windows.first?.roundedPercent, 19)
        XCTAssertEqual(codex?.plan_type, "pro")

        // Unsupported agent in applyAgentQuotaChange is ignored.
        store.applyAgentQuotaChange(
            hostID: hostID,
            change: DeckAgentQuotaChangedEvent(
                agent: "cursor",
                quota: DeckAgentQuotaSnapshot(agent: "cursor", source: "unknown", updated_at_ms: nowMs)
            )
        )
        XCTAssertNil(store.agentQuotaByHost[hostID]?[.cursor])
    }

    // MARK: - Real agent.quota Fixture Coverage (Agy 5h+7d & Codex ProMax 7d-only)

    func testRealAgentQuotaFixtureDisplaysBothWindowsForAgyAndWeeklyOnlyForCodexProMax() throws {
        let fixtureNowMs: Int64 = 1_797_855_960_000
        let fixtureNow = Date(timeIntervalSince1970: Double(fixtureNowMs) / 1000.0)
        let respJSON = """
        {
          "supported_agents": ["codex", "claude", "agy"],
          "quotas": {
            "agy": {
              "agent": "agy",
              "source": "statusline",
              "updated_at_ms": 1797855935047,
              "model": "Gemini Neon (XHigh)",
              "model_display_name": "Gemini Neon (XHigh)",
              "windows": [
                {"id": "five_hour", "window_minutes": 300, "used_percent": 18.2483, "resets_at_ms": 1797865457000},
                {"id": "seven_day", "window_minutes": 10080, "used_percent": 14.265, "resets_at_ms": 1798355954000}
              ],
              "buckets": {
                "3p-5h": {"id": "3p-5h", "window_minutes": 300, "used_percent": 0},
                "3p-weekly": {"id": "3p-weekly", "window_minutes": 10080, "used_percent": 0},
                "gemini-5h": {"id": "gemini-5h", "window_minutes": 300, "used_percent": 18.2483, "resets_at_ms": 1797865457000},
                "gemini-weekly": {"id": "gemini-weekly", "window_minutes": 10080, "used_percent": 14.265, "resets_at_ms": 1798355954000}
              }
            },
            "claude": {
              "agent": "claude",
              "source": "statusline",
              "updated_at_ms": 1797855896045,
              "model": "claude-opus-5-5",
              "model_display_name": "Opus 5.5",
              "windows": [
                {"id": "five_hour", "window_minutes": 300, "used_percent": 4, "resets_at_ms": 1797858000000},
                {"id": "seven_day", "window_minutes": 10080, "used_percent": 20, "resets_at_ms": 1797948000000}
              ]
            },
            "codex": {
              "agent": "codex",
              "source": "codex_rollout",
              "updated_at_ms": 1797853052025,
              "plan_type": "promax",
              "credits": {"balance": "0", "has_credits": false, "unlimited": false},
              "windows": [
                {"id": "primary", "window_minutes": 10080, "used_percent": 3, "resets_at_ms": 1798367886000}
              ]
            }
          }
        }
        """
        let catalogJSON = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"claude-opus-5-5","label":"Opus 5.5","efforts":["low","medium","high","xhigh","max"],"is_default":true}]},
          {"id":"codex","display_name":"Codex","installed":true,"models":[{"id":"gpt-5.6-luna","label":"GPT-5.6-Luna","efforts":["low","medium","high","xhigh"],"is_default":true}]},
          {"id":"agy","display_name":"Antigravity","installed":true,"models":[
            {"id":"gemini-4-neon","label":"Gemini Neon","efforts":["low","medium","high","xhigh"],"is_default":false},
            {"id":"gemini-4-carbon","label":"Gemini Carbon","efforts":["low","medium","high"],"is_default":false},
            {"id":"gemini-helium","label":"Gemini Helium","efforts":["low","medium","high","xhigh"],"is_default":false},
            {"id":"gemini-4-hydrogen","label":"Gemini Hydrogen","efforts":["low","medium","high","xhigh"],"is_default":false},
            {"id":"gemini-pro-orchestrator-neon","label":"Orchestrator (Neon)","efforts":[],"is_default":false},
            {"id":"gemini-pro-orchestrator","label":"Orchestrator (Carbon)","efforts":[],"is_default":false},
            {"id":"claude-opus-5-5","label":"Claude Opus 5.5","efforts":["low","medium","high"],"is_default":false},
            {"id":"claude-sonnet-5-5","label":"Claude Sonnet 5.5","efforts":["low","medium","high"],"is_default":false}
          ]}
        ]}
        """#

        let resp = try JSONDecoder().decode(DeckAgentQuotaResponse.self, from: Data(respJSON.utf8))
        let catalog = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(catalogJSON.utf8))
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        store.agentCatalogByHost[hostID] = catalog
        for (agentKey, snap) in resp.quotas {
            store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(agent: agentKey, quota: snap))
        }

        // 1. Antigravity (Gemini Neon): both 5h and 7d appear in composer badge, picker footer, rail summary & tooltip.
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-4-neon")
        let agyState = store.accountQuotaDisplayState(for: .agy, hostID: hostID, now: fixtureNow)
        guard case .active(.agy, let agyWindows, let agyBucket, _, _, _) = agyState else {
            return XCTFail("expected active agy state, got \(agyState)")
        }
        XCTAssertEqual(agyBucket, "Gemini Neon")
        XCTAssertEqual(agyWindows.map(\.label), ["5h", "7d"])
        XCTAssertEqual(agyWindows.map(\.roundedPercent), [18, 14])
        XCTAssertEqual(agyState.composerActiveLabel, "5h 18% · 7d 14%")
        XCTAssertEqual(agyState.composerAccessibilityLabel, "Antigravity 账号额度 5h 已用 18%，7d 已用 14%")
        XCTAssertEqual(agyState.railSummary(nowMs: fixtureNowMs), "Gemini Neon：5h 18% · 7d 14%")
        let agyTip = agyState.tooltipText(nowMs: fixtureNowMs)
        XCTAssertTrue(agyTip.contains("Antigravity 账号额度 · Gemini Neon"))
        XCTAssertTrue(agyTip.contains("5h：已用 18% · 2h38m 后重置"))
        XCTAssertTrue(agyTip.contains("7d：已用 14% · 5d18h 后重置"))

        // Switching to a 3P model inside Antigravity routes both 3p-5h and 3p-weekly.
        store.selectProviderModel(agent: .agy, modelID: "claude-opus-5-5")
        let agy3pState = store.accountQuotaDisplayState(for: .agy, hostID: hostID, now: fixtureNow)
        guard case .active(.agy, let agy3pWindows, let agy3pBucket, _, _, _) = agy3pState else {
            return XCTFail("expected active 3p state, got \(agy3pState)")
        }
        XCTAssertEqual(agy3pBucket, "3P")
        XCTAssertEqual(agy3pWindows.map(\.label), ["5h", "7d"])
        XCTAssertEqual(agy3pState.composerActiveLabel, "5h 0% · 7d 0%")
        let agy3pTip = agy3pState.tooltipText(nowMs: fixtureNowMs)
        XCTAssertTrue(agy3pTip.contains("Antigravity 账号额度 · 3P"))
        XCTAssertTrue(agy3pTip.contains("5h：已用 0% · 重置时间未知"))
        XCTAssertTrue(agy3pTip.contains("7d：已用 0% · 重置时间未知"))

        // 2. Codex (ProMax single primary 7d window): labeled 7d everywhere, never hardcoded 5h.
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .codex)
        let codexState = store.accountQuotaDisplayState(for: .codex, hostID: hostID, now: fixtureNow)
        guard case .active(.codex, let codexWindows, _, _, let codexPlan, _) = codexState else {
            return XCTFail("expected active codex state, got \(codexState)")
        }
        XCTAssertEqual(codexPlan, "promax")
        XCTAssertEqual(codexWindows.map(\.label), ["7d"])
        XCTAssertEqual(codexWindows.map(\.roundedPercent), [3])
        XCTAssertEqual(codexState.composerActiveLabel, "7d 3%")
        XCTAssertEqual(codexState.composerAccessibilityLabel, "Codex 账号额度 7d 已用 3%")
        XCTAssertEqual(codexState.railSummary(nowMs: fixtureNowMs), "7d 3%")
        let codexTip = codexState.tooltipText(nowMs: fixtureNowMs)
        XCTAssertTrue(codexTip.contains("Codex 账号额度 · ProMax"))
        XCTAssertTrue(codexTip.contains("7d：已用 3% · 5d22h 后重置"))
        XCTAssertFalse(codexTip.contains("5h"))
        XCTAssertFalse(codexTip.contains("Credits"))

        // 3. Claude Code: composer badge also displays both 5h and 7d (not only the tighter 7d window).
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .claude)
        let claudeState = store.accountQuotaDisplayState(for: .claude, hostID: hostID, now: fixtureNow)
        XCTAssertEqual(claudeState.composerActiveLabel, "5h 4% · 7d 20%")
        XCTAssertEqual(claudeState.railSummary(nowMs: fixtureNowMs), "5h 4% · 7d 20%")

        // 4. Rendered two-window composer badge (agy) is visibly wider than single-window badge (codex).
        let liveNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let liveShift = liveNowMs - fixtureNowMs
        let liveStore = DeckStore(autoStart: false)
        liveStore.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        liveStore.agentCatalogByHost[hostID] = catalog
        for (k, var snap) in resp.quotas {
            snap.updated_at_ms += liveShift
            snap.windows = snap.windows.map { w in
                var copy = w
                if let r = copy.resets_at_ms { copy.resets_at_ms = r + liveShift }
                return copy
            }
            snap.buckets = snap.buckets.mapValues { w in
                var copy = w
                if let r = copy.resets_at_ms { copy.resets_at_ms = r + liveShift }
                return copy
            }
            liveStore.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(agent: k, quota: snap))
        }
        liveStore.beginDraft(hostID: hostID, cwd: "/tmp", agent: .codex)
        let codexBadgeSize = fittingSize(of: DeckComposerQuotaBadge(store: liveStore, palette: .dark))
        liveStore.beginDraft(hostID: hostID, cwd: "/tmp", agent: .agy)
        liveStore.selectProviderModel(agent: .agy, modelID: "gemini-4-neon")
        let agyBadgeSize = fittingSize(of: DeckComposerQuotaBadge(store: liveStore, palette: .dark))
        XCTAssertGreaterThan(agyBadgeSize.width, codexBadgeSize.width + 25, "agy composer badge should render both 5h and 7d")
    }

    func testAntigravityLegacyBucketlessSnapshotAndUnspecifiedModelHints() {
        let legacySnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs - 30_000,
            windows: [
                DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 18.2, resets_at_ms: nowMs + 7_200_000),
                DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 14.3, resets_at_ms: nowMs + 400_000_000),
            ],
            buckets: [:],
            model: "Gemini Neon (XHigh)",
            model_display_name: "Gemini Neon (XHigh)"
        )

        // Catalog hint ("gemini-4-neon Gemini Neon") and bare ID ("gemini-4-neon") match legacy "Gemini Neon (XHigh)".
        for hint in ["gemini-4-neon Gemini Neon", "gemini-4-neon", "default", "auto", ""] {
            let state = DeckQuotaResolver.resolve(
                agent: .agy,
                snapshot: legacySnap,
                serverSupportsQuota: true,
                modelHint: hint,
                nowMs: nowMs
            )
            guard case .active(.agy, let windows, let scope, _, _, _) = state else {
                return XCTFail("expected active for legacy hint \(hint.debugDescription), got \(state)")
            }
            XCTAssertEqual(scope, "Gemini Neon", "hint=\(hint)")
            XCTAssertEqual(windows.map(\.label), ["5h", "7d"], "hint=\(hint)")
            XCTAssertEqual(state.composerActiveLabel, "5h 18% · 7d 14%", "hint=\(hint)")
        }

        // Cross-codename and cross-family hints still dim cleanly to prevent contamination.
        let carbonMismatch = DeckQuotaResolver.resolve(
            agent: .agy,
            snapshot: legacySnap,
            serverSupportsQuota: true,
            modelHint: "gemini-4-carbon Gemini Carbon",
            nowMs: nowMs
        )
        XCTAssertEqual(carbonMismatch, .dimmed(agent: .agy, reason: .modelBucketUnavailable(modelLabel: "Gemini Carbon", updatedAtMs: nowMs - 30_000)))

        let thirdPartyMismatch = DeckQuotaResolver.resolve(
            agent: .agy,
            snapshot: legacySnap,
            serverSupportsQuota: true,
            modelHint: "claude-opus-5-5 Claude Opus 5.5",
            nowMs: nowMs
        )
        XCTAssertEqual(thirdPartyMismatch, .dimmed(agent: .agy, reason: .modelBucketUnavailable(modelLabel: "3P", updatedAtMs: nowMs - 30_000)))

        // Bucketed snapshot with "default"/"auto" falls back to snapshot.model ("Gemini Neon (XHigh)").
        let bucketedSnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs - 30_000,
            buckets: [
                "gemini-5h": DeckQuotaWindowSnapshot(id: "gemini-5h", window_minutes: 300, used_percent: 18.2, resets_at_ms: nowMs + 7_200_000),
                "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 14.3, resets_at_ms: nowMs + 400_000_000),
                "3p-5h": DeckQuotaWindowSnapshot(id: "3p-5h", window_minutes: 300, used_percent: 0),
                "3p-weekly": DeckQuotaWindowSnapshot(id: "3p-weekly", window_minutes: 10_080, used_percent: 0),
            ],
            model: "Gemini Neon (XHigh)",
            model_display_name: "Gemini Neon (XHigh)"
        )
        for hint in ["default", "auto"] {
            let state = DeckQuotaResolver.resolve(
                agent: .agy,
                snapshot: bucketedSnap,
                serverSupportsQuota: true,
                modelHint: hint,
                nowMs: nowMs
            )
            XCTAssertEqual(state.composerActiveLabel, "5h 18% · 7d 14%", "bucketed hint=\(hint)")
        }
    }

    // MARK: - Hover Card Tracking, Multi-Line Layout & Live Countdown Refresh

    func testSingleLineDeckTipRemainsUnchangedAndMultiLinePlacementFlips() {
        let single = DeckTip(parsing: "关闭当前标签页 (⌘W)")
        XCTAssertFalse(single.isMultiLineCard)
        XCTAssertEqual(single.title, "关闭当前标签页")
        XCTAssertEqual(single.shortcut, "⌘W")
        let singleSize = DeckTipView.size(for: single, colors: .system(dark: true))
        XCTAssertEqual(singleSize.height, DeckTipController.height)
        XCTAssertEqual(Int(singleSize.width) % 2, 0)

        let multi = try! XCTUnwrap(DeckTip.multiline(
            "Antigravity 账号额度 · Gemini Neon\n5h：已用 18% · 2h38m 后重置\n7d：已用 14% · 5d18h 后重置\n刚刚更新",
            above: true
        ))
        XCTAssertTrue(multi.isMultiLineCard)
        XCTAssertEqual(multi.lines.count, 4)
        let multiSize = DeckTipView.size(for: multi, colors: .system(dark: true))
        XCTAssertGreaterThan(multiSize.height, DeckTipController.height + 25)
        XCTAssertEqual(Int(multiSize.width) % 2, 0)

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let composerAnchor = NSRect(x: 900, y: 50, width: 110, height: 28)
        let placedAbove = DeckTipPlacement.frame(size: multiSize, anchor: composerAnchor, above: true, screen: screen)
        XCTAssertEqual(placedAbove.minY, composerAnchor.maxY + DeckTipPlacement.gap)

        // When placed below near the bottom edge of the screen, flips cleanly above.
        let nearBottom = NSRect(x: 900, y: 20, width: 220, height: 48)
        let flipped = DeckTipPlacement.frame(size: multiSize, anchor: nearBottom, above: false, screen: screen)
        XCTAssertEqual(flipped.minY, nearBottom.maxY + DeckTipPlacement.gap)
    }

    func testQuotaTooltipTextHandlesGraceUnknownResetAndExpiredWindows() {
        // Relative window inside 30s grace period (not expired yet, resetsAtMs <= nowMs) shows "即将重置".
        let graceSnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs,
            windows: [
                DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 15.0, resets_at_ms: nowMs + 5_000, reset_relative: true)
            ]
        )
        let graceState = DeckQuotaResolver.resolve(agent: .agy, snapshot: graceSnap, serverSupportsQuota: true, nowMs: nowMs + 20_000)
        let graceTip = graceState.tooltipText(nowMs: nowMs + 20_000)
        XCTAssertTrue(graceTip.contains("5h：已用 15% · 即将重置"), graceTip)
        XCTAssertFalse(graceTip.contains("重置时间未知"), graceTip)

        // Window without resets_at_ms (e.g. agy 3P bucket) explicitly states reset time is unknown.
        let unknownResetSnap = DeckAgentQuotaSnapshot(
            agent: "agy",
            source: "statusline",
            updated_at_ms: nowMs - 10_000,
            buckets: [
                "3p-5h": DeckQuotaWindowSnapshot(id: "3p-5h", window_minutes: 300, used_percent: 0.0, resets_at_ms: nil),
                "3p-weekly": DeckQuotaWindowSnapshot(id: "3p-weekly", window_minutes: 10_080, used_percent: 0.0, resets_at_ms: nil),
            ],
            model: "claude-opus-5-5"
        )
        let unknownState = DeckQuotaResolver.resolve(agent: .agy, snapshot: unknownResetSnap, serverSupportsQuota: true, modelHint: "claude-opus-5-5", nowMs: nowMs)
        let unknownTip = unknownState.tooltipText(nowMs: nowMs)
        XCTAssertTrue(unknownTip.contains("5h：已用 0% · 重置时间未知"), unknownTip)
        XCTAssertTrue(unknownTip.contains("7d：已用 0% · 重置时间未知"), unknownTip)
    }

    func testQuotaHoverCardMountsLiveTrackingViewsAndRefreshesCountdownWhileHovered() throws {
        let savedDelays = (
            DeckTipController.initialDelay,
            DeckTipController.warmDelay,
            DeckTipController.warmWindow,
            DeckTipController.fadeDuration
        )
        DeckTipController.initialDelay = 0.02
        DeckTipController.warmDelay = 0.01
        DeckTipController.warmWindow = 0.2
        DeckTipController.fadeDuration = 0
        defer {
            DeckTipController.shared.dismiss()
            (
                DeckTipController.initialDelay,
                DeckTipController.warmDelay,
                DeckTipController.warmWindow,
                DeckTipController.fadeDuration
            ) = savedDelays
        }

        let baseNowMs: Int64 = 1_797_855_960_000
        var clockMs = baseNowMs
        let clockProvider: () -> Date = { Date(timeIntervalSince1970: Double(clockMs) / 1000.0) }

        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        store.discoveredModelsByAgent[.agy] = [
            DeckAppServerModel(id: "gemini-4-neon", model: "gemini-4-neon", displayName: "Gemini Neon", isDefault: true)
        ]
        store.applyAgentQuotaChange(
            hostID: hostID,
            change: DeckAgentQuotaChangedEvent(
                agent: "agy",
                quota: DeckAgentQuotaSnapshot(
                    agent: "agy",
                    source: "statusline",
                    updated_at_ms: 1_797_855_935_047,
                    windows: [
                        DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 18.2483, resets_at_ms: 1_797_865_457_000),
                        DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 14.265, resets_at_ms: 1_798_355_954_000),
                    ],
                    buckets: [
                        "gemini-5h": DeckQuotaWindowSnapshot(id: "gemini-5h", window_minutes: 300, used_percent: 18.2483, resets_at_ms: 1_797_865_457_000),
                        "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 14.265, resets_at_ms: 1_798_355_954_000),
                    ],
                    model: "Gemini Neon (XHigh)",
                    model_display_name: "Gemini Neon (XHigh)"
                )
            )
        )
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .agy)
        store.selectProviderModel(agent: .agy, modelID: "gemini-4-neon")

        NSApplication.shared.setActivationPolicy(.accessory)
        let size = NSSize(width: 360, height: 180)
        let root = VStack(alignment: .leading, spacing: 12) {
            DeckComposerQuotaBadge(store: store, palette: .dark, nowProvider: clockProvider)
            DeckModelPickerQuotaFooter(store: store, agent: .agy, modelHint: "gemini-4-neon Gemini Neon", palette: .dark, nowProvider: clockProvider)
                .frame(width: 254)
        }
        .padding(16)
        .frame(width: size.width, height: size.height, alignment: .topLeading)

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = hosting
        window.orderBack(nil)
        defer {
            DeckTipController.shared.dismiss()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                hosting.layoutSubtreeIfNeeded()
            }
        }
        pump(0.2)

        func collectTrackers(_ view: NSView) -> [DeckTipTrackingView] {
            var out: [DeckTipTrackingView] = []
            if let t = view as? DeckTipTrackingView { out.append(t) }
            for sub in view.subviews { out.append(contentsOf: collectTrackers(sub)) }
            return out
        }

        let trackers = collectTrackers(hosting)
        XCTAssertEqual(trackers.count, 2, "both composer badge and model picker quota footer mount live tip trackers")
        for tracker in trackers {
            XCTAssertGreaterThan(tracker.bounds.width, 40)
            XCTAssertGreaterThan(tracker.bounds.height, 20)
            XCTAssertFalse(tracker.trackingAreas.isEmpty, "tracker installs an AppKit NSTrackingArea")
        }

        // Hover over the composer badge tracker and verify the multi-line hover card opens with both reset countdowns.
        let badgeTracker = trackers[0]
        let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: badgeTracker.convert(NSPoint(x: badgeTracker.bounds.midX, y: badgeTracker.bounds.midY), to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ))
        badgeTracker.mouseEntered(with: enterEvent)
        pump(0.1)

        let tips = DeckTipController.shared
        XCTAssertTrue(tips.isVisible, "multi-line quota hover card appears")
        let initialLines = try XCTUnwrap(tips.tip?.lines)
        XCTAssertEqual(initialLines, [
            "Antigravity 账号额度 · Gemini Neon",
            "5h：已用 18% · 2h38m 后重置",
            "7d：已用 14% · 5d18h 后重置",
            "刚刚更新",
        ])
        let panelHeight = try XCTUnwrap(tips.panel?.frame.height)
        XCTAssertGreaterThan(panelHeight, DeckTipController.height + 20, "multi-line card is not clipped to 28 pt")

        // Advance clock by 2 minutes while hovered: countdown and updated-ago refresh live without re-hovering.
        clockMs += 120_000
        tips.refreshLiveTip()
        XCTAssertEqual(tips.tip?.lines, [
            "Antigravity 账号额度 · Gemini Neon",
            "5h：已用 18% · 2h36m 后重置",
            "7d：已用 14% · 5d18h 后重置",
            "更新于 2 分钟前",
        ])

        // Advance clock past the 5h reset deadline while hovered: 5h flips to "已重置" without stale percent.
        clockMs = 1_797_865_460_000
        tips.refreshLiveTip()
        let postResetLines = try XCTUnwrap(tips.tip?.lines)
        XCTAssertTrue(postResetLines.contains("5h：已重置（下次对话后更新）"), "\(postResetLines)")
        XCTAssertFalse(postResetLines.joined(separator: "\n").contains("18%"), "\(postResetLines)")
        XCTAssertTrue(postResetLines.contains { $0.hasPrefix("7d：已用 14% · ") && $0.hasSuffix(" 后重置") }, "\(postResetLines)")

        // Exit badge, then hover model picker footer tracker (covers all rows) and verify it also presents.
        badgeTracker.mouseExited(with: enterEvent)
        XCTAssertFalse(tips.isVisible)

        clockMs = baseNowMs
        let footerTracker = trackers[1]
        let footerEnter = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: footerTracker.convert(NSPoint(x: footerTracker.bounds.midX, y: footerTracker.bounds.midY), to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            trackingNumber: 2,
            userData: nil
        ))
        footerTracker.mouseEntered(with: footerEnter)
        pump(0.1)
        XCTAssertTrue(tips.isVisible)
        XCTAssertEqual(tips.tip?.lines, initialLines)

        // Verify live repeating timer automatically updates countdown without manual refreshLiveTip().
        footerTracker.mouseExited(with: footerEnter)
        XCTAssertFalse(tips.isVisible)
        tips.hover(
            footerTracker,
            tip: nil,
            tipProvider: {
                let now = clockProvider()
                let liveState = store.accountQuotaDisplayState(for: .agy, modelHint: "gemini-4-neon Gemini Neon", now: now)
                let liveNowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
                return DeckTip.multiline(liveState.tooltipText(nowMs: liveNowMs), above: false)
            },
            refreshInterval: 0.03,
            colors: .system(dark: true)
        )
        pump(0.08)
        XCTAssertTrue(tips.isVisible)
        XCTAssertTrue(tips.tip?.lines.contains("5h：已用 18% · 2h38m 后重置") == true)
        clockMs += 180_000
        pump(0.1)
        XCTAssertTrue(tips.tip?.lines.contains("5h：已用 18% · 2h35m 后重置") == true, "timer refreshes countdown automatically")
        tips.dismiss()

        // Unsupported agents mount zero DeckTipTrackingView inside DeckComposerQuotaBadge or DeckModelPickerQuotaFooter.
        let unsupportedStore = DeckStore(autoStart: false)
        unsupportedStore.beginDraft(hostID: hostID, cwd: "/tmp", agent: .cursor)
        let unsupportedHost = NSHostingView(
            rootView: VStack {
                DeckComposerQuotaBadge(store: unsupportedStore, palette: .dark)
                DeckModelPickerQuotaFooter(store: unsupportedStore, agent: .cursor, palette: .dark)
            }
        )
        unsupportedHost.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        unsupportedHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(collectTrackers(unsupportedHost).isEmpty, "unsupported agents mount zero quota tip trackers")
    }

    func testQuotaTrackingAreasClipVisibleRectToControlBoundsAcrossComposerAndModelPicker() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        let liveNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())

        func makeSession(agent: String) -> (DeckSessionSnapshot, DeckWindowSnapshot, DeckBlockSnapshot) {
            let blk = DeckBlockSnapshot(
                block_id: "block:\(agent)",
                window_id: "window:\(agent)",
                session_id: "session:quota-clip",
                title: agent,
                program_name: agent,
                cwd: "/tmp",
                cols: 80,
                rows: 24,
                pid: 100,
                foreground_group: 100,
                starting: false,
                output_seq: 1,
                statuses: [:],
                agent: agent
            )
            let win = DeckWindowSnapshot(
                window_id: "window:\(agent)",
                session_id: "session:quota-clip",
                label: "\(agent) tab",
                focused_block_id: blk.block_id,
                blocks: [blk]
            )
            let sess = DeckSessionSnapshot(
                session_id: "session:quota-clip",
                label: "Work",
                cwd: "/tmp",
                active_window_id: win.window_id,
                revision: 1,
                windows: [win]
            )
            return (sess, win, blk)
        }

        let catalogJSON = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"claude-opus-5-5","label":"Opus 5.5","efforts":["high"],"is_default":true}]},
          {"id":"codex","display_name":"Codex","installed":true,"models":[{"id":"gpt-5.3-codex","label":"GPT-5.3 Codex","efforts":["high"],"is_default":true}]},
          {"id":"traex","display_name":"TRAE","installed":true},
          {"id":"agy","display_name":"Antigravity","installed":true,"models":[{"id":"gemini-4-neon","label":"Gemini Neon","efforts":["high","xhigh"],"is_default":true},{"id":"claude-opus-5-5","label":"Claude Opus 5.5","efforts":["high"]}]},
          {"id":"cursor","display_name":"Cursor","installed":true}
        ]}
        """#
        store.agentCatalogByHost[hostID] = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(catalogJSON.utf8))
        store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
            agent: "claude",
            quota: DeckAgentQuotaSnapshot(
                agent: "claude", source: "statusline", updated_at_ms: liveNowMs - 15_000,
                windows: [
                    DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 4.0, resets_at_ms: liveNowMs + 9_000_000),
                    DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 23.0, resets_at_ms: liveNowMs + 32_000_000),
                ],
                model: "claude-opus-5-5", model_display_name: "Opus 5.5"
            )
        ))
        store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
            agent: "codex",
            quota: DeckAgentQuotaSnapshot(
                agent: "codex", source: "codex_rollout", updated_at_ms: liveNowMs - 15_000,
                windows: [
                    DeckQuotaWindowSnapshot(id: "primary", window_minutes: 10_080, used_percent: 6.0, resets_at_ms: liveNowMs + 450_000_000),
                ],
                plan_type: "promax"
            )
        ))
        store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
            agent: "agy",
            quota: DeckAgentQuotaSnapshot(
                agent: "agy", source: "statusline", updated_at_ms: liveNowMs - 15_000,
                windows: [
                    DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 13.2, resets_at_ms: liveNowMs + 7_200_000),
                    DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 22.9, resets_at_ms: liveNowMs + 400_000_000),
                ],
                buckets: [
                    "gemini-5h": DeckQuotaWindowSnapshot(id: "gemini-5h", window_minutes: 300, used_percent: 13.2, resets_at_ms: liveNowMs + 7_200_000),
                    "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 22.9, resets_at_ms: liveNowMs + 400_000_000),
                ],
                model: "Gemini Neon (XHigh)", model_display_name: "Gemini Neon (XHigh)"
            )
        ))

        let (sess, win, _) = makeSession(agent: "claude")
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true, sessions: [sess])]
        store.selectedHostID = hostID
        store.selectedSessionID = sess.session_id
        store.selectedWindowID = win.window_id

        let size = NSSize(width: 1200, height: 800)
        let root = DeckRootView(store: store, palette: .dark, onNewThread: { _, _, _ in }, onAddRemoteHost: {})
            .frame(width: size.width, height: size.height)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = hosting
        window.orderBack(nil)
        defer {
            DeckTipController.shared.dismiss()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func pump(_ view: NSView, _ seconds: TimeInterval = 0.25) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                view.layoutSubtreeIfNeeded()
            }
        }
        func collectTrackers(_ view: NSView) -> [DeckTipTrackingView] {
            var out: [DeckTipTrackingView] = []
            if let t = view as? DeckTipTrackingView { out.append(t) }
            for sub in view.subviews { out.append(contentsOf: collectTrackers(sub)) }
            return out
        }

        // 1. Composer quota badge across all three supported agents: visibleRect must match bounds (not the 1200x800 window).
        for (agentRaw, expectedHeaderPrefix) in [
            ("claude", "Claude 账号额度"),
            ("codex", "Codex 账号额度"),
            ("agy", "Antigravity 账号额度"),
        ] {
            let (s, w, _) = makeSession(agent: agentRaw)
            store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true, sessions: [s])]
            store.selectedSessionID = s.session_id
            store.selectedWindowID = w.window_id
            pump(hosting, 0.2)

            let liveTrackers = collectTrackers(hosting).filter { $0.tipProvider != nil }
            XCTAssertEqual(liveTrackers.count, 1, "composer badge mounts one live tracker for \(agentRaw)")
            let badge = try XCTUnwrap(liveTrackers.first)
            XCTAssertTrue(badge.clipsToBounds, "DeckTipTrackingView must clip to bounds so .inVisibleRect tracks only the badge")
            XCTAssertEqual(badge.visibleRect.width, badge.bounds.width, accuracy: 0.5, "composer badge visibleRect must not expand to window width (\(agentRaw))")
            XCTAssertEqual(badge.visibleRect.height, badge.bounds.height, accuracy: 0.5, "composer badge visibleRect must not expand to window height (\(agentRaw))")
            let winBounds = badge.convert(badge.bounds, to: nil)
            let winVis = badge.convert(badge.visibleRect, to: nil)
            XCTAssertEqual(winVis.origin.x, winBounds.origin.x, accuracy: 0.5)
            XCTAssertEqual(winVis.origin.y, winBounds.origin.y, accuracy: 0.5)
            let lines = try XCTUnwrap(badge.tipProvider?()?.lines)
            XCTAssertTrue(lines.first?.hasPrefix(expectedHeaderPrefix) == true, "unexpected header for \(agentRaw): \(lines)")
            XCTAssertTrue(lines.contains { $0.contains("后重置") }, "composer hover card must include reset countdown for \(agentRaw): \(lines)")
        }

        // 2. Open model picker: both the quota footer and all 3 supported provider rail icons must clip visibleRect to bounds.
        store.modelPickerOpen = true
        pump(hosting, 0.3)

        let openLiveTrackers = collectTrackers(hosting).filter { $0.tipProvider != nil }
        // 3 rail icons (claude, codex, agy) + 1 model picker quota footer + 1 composer badge = 5 live trackers.
        XCTAssertEqual(openLiveTrackers.count, 5, "model picker mounts live trackers for 3 rail icons, quota footer, and composer badge")
        for tracker in openLiveTrackers {
            XCTAssertTrue(tracker.clipsToBounds, "every live tracker must clip to bounds")
            XCTAssertEqual(tracker.visibleRect.width, tracker.bounds.width, accuracy: 0.5, "visibleRect width must equal bounds width, got \(tracker.visibleRect) vs \(tracker.bounds)")
            XCTAssertEqual(tracker.visibleRect.height, tracker.bounds.height, accuracy: 0.5, "visibleRect height must equal bounds height, got \(tracker.visibleRect) vs \(tracker.bounds)")
            let lines = try XCTUnwrap(tracker.tipProvider?()?.lines)
            XCTAssertTrue(lines.contains { $0.contains("后重置") }, "every quota hover card must include reset countdown: \(lines)")
        }

        // 3. Short scrolling rail: rail buttons scrolled out of the ScrollView clip rect must have empty visibleRect.
        let scrollStore = DeckStore(autoStart: false)
        scrollStore.agentCatalogByHost[hostID] = store.agentCatalogByHost[hostID]
        scrollStore.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        for (raw, snap) in [
            ("claude", store.agentQuotaByHost[hostID]?[.claude]),
            ("codex", store.agentQuotaByHost[hostID]?[.codex]),
            ("agy", store.agentQuotaByHost[hostID]?[.agy]),
        ] {
            if let snap {
                scrollStore.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(agent: raw, quota: snap))
            }
        }
        // Open on Cursor (bottom of the 5-agent rail) in a short 140 pt picker so Claude (top of rail) scrolls off-screen.
        scrollStore.beginDraft(hostID: hostID, cwd: "/tmp", agent: .cursor)
        let shortSize = NSSize(width: 560, height: 220)
        let shortHost = NSHostingView(rootView: DeckModelPickerPopover(store: scrollStore, palette: .dark, columnsHeight: 140).frame(width: shortSize.width, height: shortSize.height))
        shortHost.frame = NSRect(origin: .zero, size: shortSize)
        let shortWindow = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: shortSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        shortWindow.isReleasedWhenClosed = false
        shortWindow.alphaValue = 0
        shortWindow.contentView = shortHost
        shortWindow.orderBack(nil)
        defer {
            shortWindow.orderOut(nil)
            shortWindow.contentView = nil
            shortWindow.close()
        }
        pump(shortHost, 0.5)

        let shortLiveTrackers = collectTrackers(shortHost).filter { $0.tipProvider != nil }
        let claudeRail = try XCTUnwrap(shortLiveTrackers.first { $0.tipProvider?()?.lines.first?.hasPrefix("Claude 账号额度") == true })
        XCTAssertTrue(claudeRail.visibleRect.isEmpty, "scrolled-off rail icon must have empty visibleRect, got \(claudeRail.visibleRect)")
    }

    func testQuotaHoverAcceptsAllFourEdgesAndRejectsDistantStaleEvents() throws {
        let savedDelays = (
            DeckTipController.initialDelay,
            DeckTipController.warmDelay,
            DeckTipController.warmWindow,
            DeckTipController.fadeDuration
        )
        DeckTipController.initialDelay = 0.02
        DeckTipController.warmDelay = 0.01
        DeckTipController.warmWindow = 0.2
        DeckTipController.fadeDuration = 0
        defer {
            DeckTipController.shared.dismiss()
            (
                DeckTipController.initialDelay,
                DeckTipController.warmDelay,
                DeckTipController.warmWindow,
                DeckTipController.fadeDuration
            ) = savedDelays
        }

        let liveNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let clockDate = Date(timeIntervalSince1970: Double(liveNowMs) / 1000.0)
        let store = DeckStore(autoStart: false)
        let hostID = DeckHostConfig.localMac.id
        store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
        store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
            agent: "claude",
            quota: DeckAgentQuotaSnapshot(
                agent: "claude", source: "statusline", updated_at_ms: liveNowMs - 10_000,
                windows: [
                    DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 4.0, resets_at_ms: liveNowMs + 9_000_000),
                    DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 23.0, resets_at_ms: liveNowMs + 32_000_000),
                ]
            )
        ))
        store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
            agent: "codex",
            quota: DeckAgentQuotaSnapshot(
                agent: "codex", source: "codex_rollout", updated_at_ms: liveNowMs - 10_000,
                windows: [
                    DeckQuotaWindowSnapshot(id: "primary", window_minutes: 10_080, used_percent: 6.0, resets_at_ms: liveNowMs + 450_000_000),
                ],
                plan_type: "promax"
            )
        ))
        store.beginDraft(hostID: hostID, cwd: "/tmp", agent: .claude)

        NSApplication.shared.setActivationPolicy(.accessory)
        let size = NSSize(width: 360, height: 180)
        let root = VStack(alignment: .leading, spacing: 12) {
            DeckComposerQuotaBadge(store: store, palette: .dark, nowProvider: { clockDate })
            DeckModelPickerQuotaFooter(store: store, agent: .codex, palette: .dark, nowProvider: { clockDate })
                .frame(width: 254)
        }
        .padding(16)
        .frame(width: size.width, height: size.height, alignment: .topLeading)

        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = hosting
        window.orderBack(nil)
        defer {
            DeckTipController.shared.dismiss()
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func pump(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                hosting.layoutSubtreeIfNeeded()
            }
        }
        pump(0.2)

        func collectTrackers(_ view: NSView) -> [DeckTipTrackingView] {
            var out: [DeckTipTrackingView] = []
            if let t = view as? DeckTipTrackingView { out.append(t) }
            for sub in view.subviews { out.append(contentsOf: collectTrackers(sub)) }
            return out
        }

        let trackers = collectTrackers(hosting)
        XCTAssertEqual(trackers.count, 2)
        let tips = DeckTipController.shared

        for (index, tracker) in trackers.enumerated() {
            let b = tracker.bounds
            // Entering from top (y == maxY), right (x == maxX), bottom (y == minY), and left (x == minX) must all trigger the hover card.
            let edgePoints: [(String, NSPoint)] = [
                ("top", NSPoint(x: b.midX, y: b.maxY)),
                ("right", NSPoint(x: b.maxX, y: b.midY)),
                ("bottom", NSPoint(x: b.midX, y: b.minY)),
                ("left", NSPoint(x: b.minX, y: b.midY)),
            ]
            for (edgeName, localPt) in edgePoints {
                let winPt = tracker.convert(localPt, to: nil)
                let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
                    with: .mouseEntered,
                    location: winPt,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 1,
                    trackingNumber: 1,
                    userData: nil
                ))
                tracker.mouseEntered(with: enterEvent)
                pump(0.08)
                XCTAssertTrue(tips.isVisible, "tracker[\(index)] must show hover card when entering from \(edgeName) edge")
                let lines = try XCTUnwrap(tips.tip?.lines)
                XCTAssertTrue(lines.contains { $0.contains("后重置") }, "tracker[\(index)] \(edgeName) card must include reset countdown: \(lines)")
                tracker.mouseExited(with: enterEvent)
                XCTAssertFalse(tips.isVisible)
            }

            // A distant stale event far outside bounds must still be rejected.
            let farWinPt = tracker.convert(NSPoint(x: b.maxX + 80, y: b.maxY + 80), to: nil)
            let farEvent = try XCTUnwrap(NSEvent.enterExitEvent(
                with: .mouseEntered,
                location: farWinPt,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                trackingNumber: 1,
                userData: nil
            ))
            tracker.mouseEntered(with: farEvent)
            pump(0.08)
            XCTAssertFalse(tips.isVisible, "tracker[\(index)] must reject stale mouseEntered far outside bounds")
        }
    }

    /// Opt-in offscreen render probe (skipped unless `FUGUE_DECK_RENDER_DIR` is set): captures
    /// the composer quota badge and model picker quota footer with their live multi-line hover
    /// cards placed at `DeckTipPlacement.frame` across Claude, Codex and Antigravity.
    func testRenderQuotaHoverCards() throws {
        guard let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_RENDER_DIR"], !dir.isEmpty else {
            throw XCTSkip("FUGUE_DECK_RENDER_DIR not set")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)

        let baseNowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let clockDate = Date(timeIntervalSince1970: Double(baseNowMs) / 1000.0)
        let hostID = DeckHostConfig.localMac.id
        let catalogJSON = #"""
        {"platform":"macos","agents":[
          {"id":"claude","display_name":"Claude Code","installed":true,"models":[{"id":"claude-opus-5-5","label":"Opus 5.5","efforts":["high"],"is_default":true}]},
          {"id":"codex","display_name":"Codex","installed":true,"models":[{"id":"gpt-5.3-codex","label":"GPT-5.3 Codex","efforts":["high"],"is_default":true}]},
          {"id":"agy","display_name":"Antigravity","installed":true,"models":[{"id":"gemini-4-neon","label":"Gemini Neon","efforts":["high","xhigh"],"is_default":true},{"id":"claude-opus-5-5","label":"Claude Opus 5.5","efforts":["high"]}]}
        ]}
        """#
        let catalog = try JSONDecoder().decode(DeckServerAgentCatalog.self, from: Data(catalogJSON.utf8))

        func makeStore(agent: DeckAgentPreset, agyModel: String = "gemini-4-neon", dark: Bool) -> DeckStore {
            let store = DeckStore(autoStart: false)
            store.isDarkMode = dark
            store.hosts = [DeckHostRuntime(config: .localMac, isConnected: true)]
            store.agentCatalogByHost[hostID] = catalog
            store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
                agent: "claude",
                quota: DeckAgentQuotaSnapshot(
                    agent: "claude", source: "statusline", updated_at_ms: baseNowMs - 60_000,
                    windows: [
                        DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 4.0, resets_at_ms: baseNowMs + 9_000_000),
                        DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 23.0, resets_at_ms: baseNowMs + 32_000_000),
                    ],
                    model: "claude-opus-5-5", model_display_name: "Opus 5.5"
                )
            ))
            store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
                agent: "codex",
                quota: DeckAgentQuotaSnapshot(
                    agent: "codex", source: "codex_rollout", updated_at_ms: baseNowMs - 1_200_000,
                    windows: [
                        DeckQuotaWindowSnapshot(id: "primary", window_minutes: 10_080, used_percent: 6.0, resets_at_ms: baseNowMs + 450_000_000),
                    ],
                    plan_type: "promax"
                )
            ))
            store.applyAgentQuotaChange(hostID: hostID, change: DeckAgentQuotaChangedEvent(
                agent: "agy",
                quota: DeckAgentQuotaSnapshot(
                    agent: "agy", source: "statusline", updated_at_ms: baseNowMs - 15_000,
                    windows: [
                        DeckQuotaWindowSnapshot(id: "five_hour", window_minutes: 300, used_percent: 13.2, resets_at_ms: baseNowMs + 7_200_000),
                        DeckQuotaWindowSnapshot(id: "seven_day", window_minutes: 10_080, used_percent: 22.9, resets_at_ms: baseNowMs + 400_000_000),
                    ],
                    buckets: [
                        "gemini-5h": DeckQuotaWindowSnapshot(id: "gemini-5h", window_minutes: 300, used_percent: 13.2, resets_at_ms: baseNowMs + 7_200_000),
                        "gemini-weekly": DeckQuotaWindowSnapshot(id: "gemini-weekly", window_minutes: 10_080, used_percent: 22.9, resets_at_ms: baseNowMs + 400_000_000),
                        "3p-5h": DeckQuotaWindowSnapshot(id: "3p-5h", window_minutes: 300, used_percent: 0.0, resets_at_ms: nil),
                        "3p-weekly": DeckQuotaWindowSnapshot(id: "3p-weekly", window_minutes: 10_080, used_percent: 15.2, resets_at_ms: baseNowMs + 560_000_000),
                    ],
                    model: "Gemini Neon (XHigh)", model_display_name: "Gemini Neon (XHigh)"
                )
            ))
            store.beginDraft(hostID: hostID, cwd: "/tmp", agent: agent)
            if agent == .agy {
                store.selectProviderModel(agent: .agy, modelID: agyModel)
            }
            return store
        }

        func capture<V: View>(_ view: V, size: NSSize, dark: Bool, fileName: String) throws {
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer {
                window.orderOut(nil)
                window.contentView = nil
                window.close()
            }
            let end = Date().addingTimeInterval(0.35)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                hosting.layoutSubtreeIfNeeded()
            }
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(fileName))
        }

        // Composite sheet: Composer badge + hover card (above) for Claude, Codex, Agy (Gemini & 3P) in Dark & Light.
        for dark in [true, false] {
            let palette: DeckPalette = dark ? .dark : .light
            let tipColors = DeckTipColors.system(dark: dark)
            let cases: [(String, DeckAgentPreset, String)] = [
                ("Claude", .claude, "claude-opus-5-5"),
                ("Codex", .codex, "gpt-5.3-codex"),
                ("Antigravity (Gemini)", .agy, "gemini-4-neon"),
                ("Antigravity (3P)", .agy, "claude-opus-5-5"),
            ]
            let sheet = HStack(alignment: .bottom, spacing: 20) {
                ForEach(Array(cases.enumerated()), id: \.offset) { _, item in
                    let store = makeStore(agent: item.1, agyModel: item.2, dark: dark)
                    let state = store.accountQuotaDisplayState(for: item.1, now: clockDate)
                    let tip = DeckTip.multiline(state.tooltipText(nowMs: baseNowMs), above: true)!
                    let tipSize = DeckTipView.size(for: tip, colors: tipColors)
                    VStack(spacing: 6) {
                        Text(item.0)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                        DeckTipView(tip: tip, colors: tipColors, fixedSize: tipSize)
                            .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 8, y: 3)
                        DeckComposerQuotaBadge(store: store, palette: palette, nowProvider: { clockDate })
                            .background(palette.composerBg, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                    }
                    .padding(12)
                    .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(20)
            .background(palette.sidebarBg)
            .frame(width: 980, height: 210)

            try capture(sheet, size: NSSize(width: 980, height: 210), dark: dark, fileName: "quota-composer-hover-\(dark ? "dark" : "light").png")
        }

        // Model picker + live hover card below footer for Antigravity (dark) and Claude (light).
        for (name, agent, dark) in [("agy-dark", DeckAgentPreset.agy, true), ("claude-light", DeckAgentPreset.claude, false)] {
            let palette: DeckPalette = dark ? .dark : .light
            let tipColors = DeckTipColors.system(dark: dark)
            let store = makeStore(agent: agent, dark: dark)
            let state = store.accountQuotaDisplayState(for: agent, now: clockDate)
            let tip = DeckTip.multiline(state.tooltipText(nowMs: baseNowMs), above: false)!
            let tipSize = DeckTipView.size(for: tip, colors: tipColors)
            let scene = VStack(spacing: 5) {
                DeckModelPickerPopover(store: store, palette: palette)
                DeckTipView(tip: tip, colors: tipColors, fixedSize: tipSize)
                    .shadow(color: .black.opacity(dark ? 0.45 : 0.14), radius: 8, y: 3)
            }
            .padding(20)
            .frame(width: 580, height: 500, alignment: .top)
            .background(palette.canvasBg)

            try capture(scene, size: NSSize(width: 580, height: 500), dark: dark, fileName: "quota-picker-hover-\(name).png")
        }

        // The three reasons there is no quota: the badge with its hover card, and the picker's footer.
        for dark in [true, false] {
            let palette: DeckPalette = dark ? .dark : .light
            let tipColors = DeckTipColors.system(dark: dark)
            let sheet = HStack(alignment: .bottom, spacing: 16) {
                ForEach(["not_connected", "no_plan", "no_reading"], id: \.self) { reason in
                    let store = makeStore(agent: .claude, dark: dark)
                    let _ = store.agentQuotaByHost[hostID]?[.claude] = DeckAgentQuotaSnapshot(
                        agent: "claude", source: "statusline", updated_at_ms: 0, unavailable: reason)
                    let tip = DeckTip.multiline(store.accountQuotaDisplayState(for: .claude, now: clockDate).tooltipText(nowMs: baseNowMs), above: true)!
                    VStack(spacing: 6) {
                        DeckTipView(tip: tip, colors: tipColors, fixedSize: DeckTipView.size(for: tip, colors: tipColors))
                        DeckComposerQuotaBadge(store: store, palette: palette, nowProvider: { clockDate })
                        DeckModelPickerQuotaFooter(store: store, agent: .claude, modelHint: nil, palette: palette, nowProvider: { clockDate })
                            .frame(width: 236)
                    }
                }
            }
            .padding(20)
            .frame(width: 1100, height: 220)
            .background(palette.canvasBg)
            try capture(sheet, size: NSSize(width: 1100, height: 220), dark: dark, fileName: "quota-reasons-\(dark ? "dark" : "light").png")
        }
    }

    private func fittingSize<V: View>(of view: V) -> CGSize {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }
}
