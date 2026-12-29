import CryptoKit
import Darwin
import FugueCodingAgents
import os
import XCTest
import CTerminal
@testable import Fugue
import FugueTestDefaults

extension FeishuBridgeTests {
    func testModelCatalogParsersAndLaunchCommandsAcrossAllAgents() throws {
        // 1. Codex `debug models --bundled` parser
        let codexJSON = """
        {
          "models": [
            {
              "slug": "gpt-6.1-sol",
              "display_name": "GPT-6.1-Sol",
              "visibility": "list",
              "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}, {"effort": "xhigh"}],
              "service_tiers": [{"id": "priority", "name": "Fast"}]
            },
            {
              "slug": "gpt-hidden-internal",
              "display_name": "Hidden",
              "visibility": "hide",
              "supported_reasoning_levels": [{"effort": "low"}]
            },
            {
              "slug": "gpt-5.2-lite",
              "display_name": "",
              "visibility": "list",
              "supported_reasoning_levels": []
            }
          ]
        }
        """
        let codexModels = FeishuAgentModelCatalog.parseCodex(codexJSON)
        XCTAssertEqual(codexModels.map(\.id), ["gpt-6.1-sol", "gpt-5.2-lite"])
        XCTAssertEqual(codexModels[0].pickerLabel, "GPT-6.1-Sol")
        XCTAssertEqual(codexModels[0].efforts, ["low", "high", "xhigh"])
        XCTAssertTrue(codexModels[0].supportsFastMode)
        XCTAssertFalse(codexModels[1].supportsFastMode)

        // 2. Claude `list_models` stream-json control response parser
        let claudeStream = """
        {"type":"system","subtype":"init"}
        {"type":"control_response","response":{"subtype":"success","request_id":"req-1","response":{"models":[
          {"value":"default","resolvedModel":"claude-opus-5-5[1m]","displayName":"Default (recommended)","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true},
          {"value":"opus[1m]","resolvedModel":"claude-opus-5-5[1m]","displayName":"Opus (1M context)","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true},
          {"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet","supportsEffort":true,"supportedEffortLevels":["low","medium","high"],"supportsFastMode":false},
          {"value":"old-disabled","resolvedModel":"claude-2","disabled":true}
        ]}}}
        """.replacingOccurrences(of: "\n  ", with: "")
            .replacingOccurrences(of: "\n]", with: "]")
        let claudeModels = try XCTUnwrap(FeishuAgentModelCatalog.parseClaudeListModels(claudeStream, expectedRequestID: "req-1"))
        XCTAssertEqual(claudeModels.map(\.id), ["claude-opus-5-5[1m]", "claude-sonnet-5-5"])
        XCTAssertTrue(claudeModels[0].isDefault)
        XCTAssertTrue(claudeModels[0].supportsFastMode)
        XCTAssertEqual(claudeModels[1].pickerLabel, "Sonnet 5.5")
        XCTAssertFalse(claudeModels[1].supportsFastMode)

        // 3. Antigravity `agy models` parser (collapses multi-effort families into base model + efforts; keeps single-variant & non-effort models without --effort)
        let agyOutput = """
        \r⠋ Fetching available models...\r\u{1B}[36mgemini-4-carbon-medium\u{1B}[0m    Gemini 4 Carbon (Medium)
        gemini-4-carbon-high      Gemini 4 Carbon (High)
        gemini-4-carbon-low       Gemini 4 Carbon (Low)
        gemini-4-hydrogen-high    Gemini 4 Hydrogen (High)
        gemini-4-hydrogen-xhigh   Gemini 4 Hydrogen (XHigh)
        gemini-pro-orchestrator   Orchestrator (Carbon)
        gpt-oss-120b-medium       GPT-OSS 120B (Medium)
        """
        let agyHelp = "  --effort  Reasoning effort for the current CLI session (low|medium|high|xhigh|max)"
        let agyModels = FeishuAgentModelCatalog.parseAntigravity(agyOutput, helpOutput: agyHelp)
        XCTAssertEqual(agyModels.map(\.id), ["gemini-4-carbon", "gemini-4-hydrogen", "gemini-pro-orchestrator", "gpt-oss-120b-medium"])
        XCTAssertEqual(agyModels[0].pickerLabel, "Gemini 4 Carbon")
        XCTAssertEqual(agyModels[0].efforts, ["low", "medium", "high"])
        XCTAssertEqual(agyModels[1].pickerLabel, "Gemini 4 Hydrogen")
        XCTAssertEqual(agyModels[1].efforts, ["high", "xhigh"])
        XCTAssertEqual(agyModels[2].efforts, [])
        XCTAssertEqual(agyModels[3].efforts, [])
        XCTAssertFalse(agyModels[0].supportsFastMode)

        // 3b. Updated static fallbacks & searchPath coverage for GUI bundle environments
        let claudeStatic = FeishuAgentModelCatalog.claudeStaticCatalog(helpOutput: nil)
        XCTAssertTrue(claudeStatic.contains(where: { $0.id == "claude-opus-5-5" && $0.isDefault }))
        XCTAssertTrue(claudeStatic.contains(where: { $0.id == "claude-fable-5-2" && $0.supportsFastMode }))
        XCTAssertTrue(claudeStatic.contains(where: { $0.id == "claude-fable-5-1" }))

        let guiSearchPath = FeishuAgentCLIRunner.searchPath(from: "/usr/bin:/bin")
        XCTAssertTrue(guiSearchPath.contains("/.gemini/antigravity-cli/bin"))
        XCTAssertTrue(guiSearchPath.contains("/.bun/bin"))

        // 3c. Early-exit runner stops as soon as `stopWhenOutputMatches` triggers instead of blocking until process exit
        let t0 = CFAbsoluteTimeGetCurrent()
        let earlyOut = FeishuAgentCLIRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "printf '{\"ready\":true}\\n'; sleep 10"],
            timeout: 5.0,
            stopWhenOutputMatches: { $0.contains("{\"ready\":true}") }
        )
        let earlyElapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertEqual(earlyOut?.trimmingCharacters(in: .whitespacesAndNewlines), "{\"ready\":true}")
        XCTAssertLessThan(earlyElapsed, 2.0, "stopWhenOutputMatches must return immediately without waiting for slow exit")

        // 4. Interactive TUI launch command generation
        XCTAssertEqual(
            FeishuLauncherAgent.codex.buildLaunchCommandLine(
                model: "gpt-6.1-sol",
                effort: "high",
                fastMode: true,
                initialPrompt: "review PR"
            ),
            #"codex -m gpt-6.1-sol -c 'model_reasoning_effort="high"' -c 'service_tier="priority"' -- 'review PR'"#
        )
        XCTAssertEqual(
            FeishuLauncherAgent.claude.buildLaunchCommandLine(
                model: "claude-opus-5-5[1m]",
                effort: "max",
                fastMode: true,
                initialPrompt: "fix tests"
            ),
            #"claude --model 'claude-opus-5-5[1m]' --effort max --settings '{"fastMode":true}' -- 'fix tests'"#
        )
        XCTAssertEqual(
            FeishuLauncherAgent.antigravity.buildLaunchCommandLine(
                model: "gemini-4-carbon",
                effort: "high",
                fastMode: true,
                initialPrompt: "check UI"
            ),
            "agy --model gemini-4-carbon --effort high -i 'check UI'"
        )
        XCTAssertEqual(
            FeishuLauncherAgent.antigravity.buildLaunchCommandLine(
                model: "gpt-oss-120b-medium",
                effort: "xhigh",
                fastMode: true,
                initialPrompt: "check UI"
            ),
            "agy --model gpt-oss-120b-medium -i 'check UI'"
        )
        XCTAssertEqual(
            FeishuLauncherAgent.traex.buildLaunchCommandLine(
                model: "Seed-Evolving",
                effort: "high",
                fastMode: true,
                initialPrompt: "review PR"
            ),
            #"traex -m Seed-Evolving -c 'model_reasoning_effort="high"' -c 'service_tier="priority"' -- 'review PR'"#
        )
    }

    func testTraexRolloutHistoryMutationAndTranscriptExtraction() throws {
        let root = URL(fileURLWithPath: "/tmp/fugue-traex-rollout-\(UUID().uuidString)", isDirectory: true)
        let sessionDir = root.appendingPathComponent(".trae/cli/sessions/2026/11/15", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let cwd = "/Users/developer/repos/Fugue"
        let threadID = "019d8f34-1234-7000-8000-000000000099"
        let rolloutURL = sessionDir.appendingPathComponent("rollout-2026-11-15T18-00-00-\(threadID).jsonl", isDirectory: false)
        let jsonl = [
            #"{"timestamp":"2026-11-15T10:00:00Z","type":"session_meta","payload":{"id":"\#(threadID)","cwd":"\#(cwd)"}}"#,
            #"{"timestamp":"2026-11-15T10:00:01Z","type":"history_mutation","payload":{"operation":"append","items":[{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(cwd)"}]},{"type":"message","role":"user","content":[{"type":"input_text","text":"帮我检查构建状态"}]},{"type":"custom_tool_call","name":"apply_patch","call_id":"call_1","input":"*** Begin Patch"},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"已完成构建检查。"}]}]}}"#,
            #"{"timestamp":"2026-11-15T10:00:02Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"构建已通过。"}}"#
        ].joined(separator: "\n") + "\n"
        try Data(jsonl.utf8).write(to: rolloutURL)

        let transcript = try XCTUnwrap(FeishuTranscriptExtractor.parseCodexJSONL(jsonl))
        XCTAssertEqual(transcript.userPrompt, "帮我检查构建状态")
        XCTAssertEqual(transcript.assistantMarkdown, "已完成构建检查。")
        XCTAssertEqual(transcript.turnState, .completed)
        XCTAssertTrue(transcript.recentTools.contains(where: { $0.name == "apply_patch" }))

        let fallbackTaskCompleteJSONL = [
            #"{"timestamp":"2026-11-15T10:00:00Z","type":"session_meta","payload":{"id":"\#(threadID)","cwd":"\#(cwd)"}}"#,
            #"{"timestamp":"2026-11-15T10:00:01Z","type":"history_mutation","payload":{"operation":"append","items":[{"type":"message","role":"user","content":[{"type":"input_text","text":"只运行测试"}]},{"type":"custom_tool_call","name":"apply_patch","call_id":"call_2","input":"*** Begin Patch"}]}}"#,
            #"{"timestamp":"2026-11-15T10:00:02Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"构建已通过。"}}"#
        ].joined(separator: "\n") + "\n"
        let fallbackTranscript = try XCTUnwrap(FeishuTranscriptExtractor.parseCodexJSONL(fallbackTaskCompleteJSONL))
        XCTAssertEqual(fallbackTranscript.userPrompt, "只运行测试")
        XCTAssertEqual(fallbackTranscript.assistantMarkdown, "构建已通过。")
        XCTAssertEqual(fallbackTranscript.turnState, .completed)

        // The TRAE adapter reads the rollout its process has open (located by thread ID).
        let extracted = try XCTUnwrap(AgentTranscriptTailReader().read(
            AgentSessionLocation(agent: .traex, sessionID: threadID, url: rolloutURL)
        )?.summary)
        XCTAssertEqual(extracted.userPrompt, "帮我检查构建状态")
        XCTAssertEqual(extracted.assistantMarkdown, "已完成构建检查。")
        XCTAssertTrue(extracted.recentTools.contains(where: { $0.name == "apply_patch" }))
    }

    @MainActor
    func testLauncherModelCascadeFastModeVisibilityAndCustomModelValidation() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }

        _ = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in "" }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.modelCatalogDiscoverer = { agent in
            switch agent {
            case .claude:
                return [
                    FeishuAgentModelOption(
                        id: "claude-opus-5-5[1m]",
                        label: "Opus 5.5 (1M context)",
                        efforts: ["low", "medium", "high", "max"],
                        isDefault: true,
                        supportsFastMode: true
                    ),
                    FeishuAgentModelOption(
                        id: "claude-haiku-4-5-20251001",
                        label: "Haiku 4.5",
                        efforts: [],
                        isDefault: false,
                        supportsFastMode: false
                    )
                ]
            default:
                return FeishuAgentModelCatalog.staticFallback(for: agent)
            }
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_cascade_models",
            appSecret: "sec_cascade_models",
            targetID: "ou_owner_models",
            receiveIDType: .openID,
            domain: .feishu,
            autoBindAgentPanes: false,
            ownerOpenID: "ou_owner_models"
        ))

        // 1. Bare `new` command opens Launcher with empty prompt
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_wake_models",
            messageID: "om_wake_m1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_models",
            chatType: "p2p",
            senderOpenID: "ou_owner_models",
            text: "new"
        )))
        let launcherID = mockMessaging.postedCards[0].id

        // 2. Cascade Agent -> `claude`: default model is `Opus 5.5 (1M context)` which supports both Effort & Fast Mode!
        let claudeResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_cascade_claude",
            openMessageID: launcherID,
            openChatID: "oc_dm_models",
            operatorOpenID: "ou_owner_models",
            value: ["op": "launcher_select_agent", "option": "claude"]
        )))
        let claudeCard = try XCTUnwrap((claudeResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(claudeCard, cardName: "ClaudeDefaultLauncherCard", allowStandaloneButtons: true)
        let claudeRaw = String(decoding: try JSONSerialization.data(withJSONObject: claudeCard), as: UTF8.self)
        XCTAssertTrue(claudeRaw.contains("Opus 5.5 (1M context)"))
        XCTAssertTrue(claudeRaw.contains("\"name\":\"effort\""))
        XCTAssertTrue(claudeRaw.contains("\"name\":\"fast_mode\""))

        // 3. Cascade Model -> `claude-haiku-4-5-20251001`: neither Effort nor Fast Mode is supported -> both hide cleanly!
        let haikuResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_cascade_haiku",
            openMessageID: launcherID,
            openChatID: "oc_dm_models",
            operatorOpenID: "ou_owner_models",
            value: ["op": "launcher_select_model", "option": "claude-haiku-4-5-20251001"]
        )))
        let haikuCard = try XCTUnwrap((haikuResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(haikuCard, cardName: "HaikuLauncherCard", allowStandaloneButtons: true)
        let haikuRaw = String(decoding: try JSONSerialization.data(withJSONObject: haikuCard), as: UTF8.self)
        XCTAssertFalse(haikuRaw.contains("\"name\":\"effort\""), "Effort selector must hide for models without reasoning effort")
        XCTAssertFalse(haikuRaw.contains("\"name\":\"fast_mode\""), "Fast mode checker must hide for models without fast mode")

        // 4. Cascade Model -> `__custom__`: reveals `custom_model` input + Effort + Fast Mode
        let customResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_cascade_custom_model",
            openMessageID: launcherID,
            openChatID: "oc_dm_models",
            operatorOpenID: "ou_owner_models",
            value: ["op": "launcher_select_model", "option": "__custom__"]
        )))
        let customCard = try XCTUnwrap((customResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(customCard, cardName: "CustomModelLauncherCard", allowStandaloneButtons: true)
        let customRaw = String(decoding: try JSONSerialization.data(withJSONObject: customCard), as: UTF8.self)
        XCTAssertTrue(customRaw.contains("\"name\":\"custom_model\""))
        XCTAssertTrue(customRaw.contains("\"name\":\"fast_mode\""))

        // Submitting empty custom_model returns a warning toast and keeps the Launcher open
        let emptyCustomResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_submit_empty_custom",
            openMessageID: launcherID,
            openChatID: "oc_dm_models",
            operatorOpenID: "ou_owner_models",
            value: ["op": "launcher_submit"],
            formValue: ["custom_model": "   ", "prompt": ""]
        )))
        XCTAssertEqual((emptyCustomResp?["toast"] as? [String: Any])?["type"] as? String, "warning")
        XCTAssertNotNil(coordinator.activeLaunchers[launcherID])

        // Submitting valid `custom_model` + `effort: max` + `fast_mode: 1` spawns Tab 2 in `model` and launches Claude with quoted `[1m]`
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_submit_valid_custom",
            openMessageID: launcherID,
            openChatID: "oc_dm_models",
            operatorOpenID: "ou_owner_models",
            value: ["op": "launcher_submit"],
            formValue: [
                "custom_model": "claude-opus-5-5[1m]",
                "effort": "max",
                "fast_mode": "1",
                "prompt": ""
            ]
        )))
        XCTAssertEqual(model.tabs.count, 2)
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(
            deliveredPrompts[0].text,
            #"claude --model 'claude-opus-5-5[1m]' --effort max --settings '{"fastMode":true}'"#
        )
    }

    @MainActor
    func testTopicCardRelayButtonAndSlashRelayCascadeSessionAgentModelEffortFast() async throws {
        let mockMessaging = MockFeishuMessaging()
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.system) }

        let sessionStore = WorkspaceSessionStore()
        let tempDir1 = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-relay-src-\(UUID().uuidString)", isDirectory: true)
        let tempDir2 = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-relay-dst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir1)
            try? FileManager.default.removeItem(at: tempDir2)
        }

        let model1 = WorkspaceModel(cwd: tempDir1.path, defaults: defaults, startShell: false, sessionStore: sessionStore)
        defer {
            for s in Array(sessionStore.sessions) {
                s.closeAll()
            }
        }
        let sourcePane = try XCTUnwrap(model1.newTab(
            cwd: tempDir1.path,
            command: .testAgent()
        ))
        sourcePane.title = "Claude Code"
        try await waitForProcess(in: sourcePane)

        var screenByPaneID: [UUID: String] = [
            sourcePane.id: "⏺ Plan complete: add actor-isolated lock around session registry."
        ]
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { sessionStore.sessions }
        )
        coordinator.terminalCaptureProvider = { pane in
            screenByPaneID[pane.id] ?? ""
        }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.sessionCreator = { dir, name in
            let created = model1.createSession(name: name, cwd: dir, select: true)
            if created.focusedPane == nil {
                _ = created.newTab(
                    cwd: dir,
                    command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                    label: name,
                    focus: true
                )
            }
            return created
        }
        coordinator.modelCatalogDiscoverer = { agent in
            FeishuAgentModelCatalog.staticFallback(for: agent)
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_relay_test",
            appSecret: "sec_relay_test",
            targetID: "oc_relay_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_owner_relay"
        ))

        // 1. Bind source Claude Code pane -> posts TopicRootCard (`om_root_1`) containing `open_relay_launcher`
        let rawSourceBinding = try await coordinator.syncPaneInternal(
            pane: sourcePane,
            in: model1,
            force: true,
            allowCreateTopic: true
        )
        let sourceBinding = try XCTUnwrap(rawSourceBinding)
        XCTAssertEqual(sourceBinding.rootMessageID, "om_root_1")
        let sourceRootJSON = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        XCTAssertTrue(sourceRootJSON.contains("open_relay_launcher"))
        XCTAssertTrue(sourceRootJSON.contains("接力给其他智能体"))

        // 2. Owner taps `⇄ 接力给其他智能体…` on `om_root_1` -> posts Relay Launcher Card (`om_root_2`) defaulting to `Codex`
        let openRelayResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_open_relay_1",
            openMessageID: "om_root_1",
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "open_relay_launcher", "block": sourceBinding.blockID]
        )))
        XCTAssertEqual((openRelayResp?["toast"] as? [String: Any])?["type"] as? String, "info")
        XCTAssertEqual(mockMessaging.postedCards.count, 2, "Source TopicRootCard stays intact while Relay Launcher posts as om_root_2")
        let relayLauncherID = mockMessaging.postedCards[1].id
        XCTAssertEqual(relayLauncherID, "om_root_2")

        let relayLauncherObj = try XCTUnwrap(JSONSerialization.jsonObject(with: mockMessaging.postedCards[1].data) as? [String: Any])
        assertValidFeishuCard20Root(relayLauncherObj, cardName: "RelayLauncherCard", allowStandaloneButtons: true)
        let relayLauncherRaw = String(decoding: mockMessaging.postedCards[1].data, as: UTF8.self)
        XCTAssertTrue(relayLauncherRaw.contains("来自 Claude Code"))
        XCTAssertTrue(relayLauncherRaw.contains("\"initial_option\":\"codex\""), "Relaying from Claude Code must auto-suggest Codex")
        XCTAssertTrue(relayLauncherRaw.contains("\"name\":\"relay_role\""))
        XCTAssertTrue(relayLauncherRaw.contains("\"name\":\"model_target\""))
        XCTAssertTrue(relayLauncherRaw.contains("\"name\":\"effort\""))
        XCTAssertTrue(relayLauncherRaw.contains("\"name\":\"fast_mode\""))

        // 3. Cascade Model -> `gpt-6.1-sol`, then submit Relay with `relay_role = reviewAndTest`, `effort = xhigh`, `fast_mode = 1`
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_relay_select_model",
            openMessageID: relayLauncherID,
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "launcher_select_model", "option": "gpt-6.1-sol"]
        )))

        let relaySubmitResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_relay_submit_1",
            openMessageID: relayLauncherID,
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "launcher_submit"],
            formValue: [
                "relay_role": "reviewAndTest",
                "effort": "xhigh",
                "fast_mode": "1",
                "prompt": "重点审查并发锁与异常分支"
            ]
        )))
        XCTAssertEqual((relaySubmitResp?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(mockMessaging.postedCards.count, 2, "Relay Launcher Card must transform in-place into Partner TopicRootCard")
        XCTAssertEqual(model1.tabs.count, 2, "Must open a new Tab in the chosen Session for the partner agent")
        XCTAssertEqual(model1.agentRelayHistory.count, 1)
        XCTAssertEqual(model1.agentRelayHistory[0].sourcePaneID, sourcePane.id)
        XCTAssertEqual(model1.agentRelayHistory[0].targetHarness, .codex)
        XCTAssertEqual(model1.agentRelayHistory[0].role, .reviewAndTest)

        // Verify `.fugue/relay/latest.md` captured the source terminal viewport & custom instruction
        let latestPacketPath = tempDir1.appendingPathComponent(".fugue/relay/latest.md").path
        let packetMarkdown = try String(contentsOfFile: latestPacketPath, encoding: .utf8)
        XCTAssertTrue(packetMarkdown.contains("actor-isolated lock around session registry"))
        XCTAssertTrue(packetMarkdown.contains("重点审查并发锁与异常分支"))

        // Verify exact CLI launch command with model, reasoning effort, fast mode, and relative `.fugue/relay/handoff-...md`
        XCTAssertEqual(deliveredPrompts.count, 1)
        let partnerPaneID = deliveredPrompts[0].paneID
        let partnerCmd = deliveredPrompts[0].text
        let extractedPartner = try extractLaunchPromptFile(from: partnerCmd)
        XCTAssertEqual(
            extractedPartner.prefix,
            #"codex -m gpt-6.1-sol -c 'model_reasoning_effort="xhigh"' -c 'service_tier="priority"' --"#
        )
        XCTAssertTrue(extractedPartner.contents.contains(".fugue/relay/handoff-"))
        XCTAssertTrue(extractedPartner.contents.contains("重点审查并发锁与异常分支"))

        let partnerBinding = try XCTUnwrap(coordinator.boundTopics[partnerPaneID])
        XCTAssertEqual(partnerBinding.rootMessageID, relayLauncherID)
        XCTAssertEqual(partnerBinding.agentName, "Codex")

        // Verify transformed Partner TopicRootCard does not duplicate `Codex · Codex · ...` and keeps Relay button
        let transformedPartnerCard = try XCTUnwrap((relaySubmitResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        assertValidFeishuCard20Root(
            transformedPartnerCard,
            cardName: "PartnerTopicRootCard",
            forbiddenTags: ["form", "input", "select_static", "checker"],
            allowStandaloneButtons: true
        )
        let transformedPartnerStr = String(decoding: try JSONSerialization.data(withJSONObject: transformedPartnerCard), as: UTF8.self)
        XCTAssertFalse(transformedPartnerStr.contains("Codex · Codex"))
        XCTAssertTrue(transformedPartnerStr.contains("Codex · 编码 → 审查"))

        // 4. Sending `/relay 补充跨仓库集成测试` inside `om_root_2`'s thread opens a second Relay Launcher (`om_root_3`),
        //    and cascading `session_target` -> `new_session` (`tempDir2`) uses an absolute archive path for cross-dir handoff!
        screenByPaneID[partnerPaneID] = "• Review finished: found 1 missing unlock path."
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_slash_relay_in_thread",
            messageID: "om_user_slash_relay",
            rootID: relayLauncherID,
            parentID: partnerBinding.streamingMessageID,
            chatID: "oc_relay_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_relay",
            text: "/relay 补充跨仓库集成测试"
        )))
        XCTAssertEqual(deliveredPrompts.count, 1, "/relay inside topic must open Relay Launcher instead of sending literal '/relay' to PTY")
        XCTAssertEqual(mockMessaging.postedCards.count, 3)
        let secondRelayID = mockMessaging.postedCards[2].id
        let secondRelayRaw = String(decoding: mockMessaging.postedCards[2].data, as: UTF8.self)
        XCTAssertTrue(secondRelayRaw.contains("来自 Codex"))
        XCTAssertTrue(secondRelayRaw.contains("\"initial_option\":\"claude\""), "Relaying from Codex must auto-suggest complementary partner Claude Code")
        XCTAssertTrue(secondRelayRaw.contains("补充跨仓库集成测试"))

        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_relay2_new_session",
            openMessageID: secondRelayID,
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "launcher_select_session", "option": "new_session"]
        )))
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_relay2_agent_agy",
            openMessageID: secondRelayID,
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "launcher_select_agent", "option": "antigravity"]
        )))
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_relay2_submit",
            openMessageID: secondRelayID,
            openChatID: "oc_relay_chat_1",
            operatorOpenID: "ou_owner_relay",
            value: ["op": "launcher_submit"],
            formValue: [
                "custom_cwd": tempDir2.path,
                "session_name": "IntegrationRepo",
                "effort": "high",
                "prompt": "补充跨仓库集成测试"
            ]
        )))

        XCTAssertEqual(sessionStore.sessions.count, 2, "Cross-repo relay with new_session must create a 2nd Fugue Session")
        XCTAssertEqual(deliveredPrompts.count, 2)
        let crossRepoCmd = deliveredPrompts[1].text
        let extractedCrossRepo = try extractLaunchPromptFile(from: crossRepoCmd)
        XCTAssertEqual(extractedCrossRepo.prefix, "agy --effort high -i")
        XCTAssertTrue(
            extractedCrossRepo.contents.contains(tempDir1.appendingPathComponent(".fugue/relay/handoff-").path),
            "Cross-directory Session relay must pass the absolute handoff archive path so the partner agent in tempDir2 can read it"
        )
    }

    @MainActor
    func testLiveWebTerminalSingleButtonEntryAndInteractiveWebSocketSession() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let liveShellPane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: TerminalLaunchCommand(arguments: ["/bin/sh", "-i"]),
            label: "Codex"
        ))
        _ = try liveShellPane.setLabel("Codex")
        // The web terminal needs a live shell behind it. A label does not make the tab an agent's, so
        // the shell stands in for one through an agent status hook: "done", which shell prompts keep.
        try await waitForProcess(in: liveShellPane)
        liveShellPane.statuses["agent"] = ProgramStatus(
            id: "agent", state: 2, kind: 0, progress: -1, app: "codex", message: "", title: "Codex", since: Date()
        )

        // Seed ANSI green output into the real PTY before any WebSocket client attaches
        liveShellPane.send(Data("printf '\\033[32mSEED_READY_%d\\033[0m\\n' 42\r".utf8))
        let seedDeadline = Date().addingTimeInterval(3.0)
        while !liveShellPane.capture().contains("SEED_READY_42") && Date() < seedDeadline {
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(liveShellPane.capture().contains("SEED_READY_42"))

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }

        // 1. Direct Message (`open_id`) mode: single `🖥 网页终端` button on TopicRootCard is a direct 1-click `open_url` button!
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_web_1",
            appSecret: "sec_web_1",
            targetID: "ou_owner_web",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_web"
        ))

        let dmBinding = try await coordinator.syncPaneInternal(
            pane: liveShellPane,
            in: model,
            force: true,
            allowCreateTopic: true
        )
        XCTAssertNotNil(dmBinding)
        XCTAssertTrue(coordinator.webTerminalServer.isRunning)
        let serverPort = coordinator.webTerminalServer.port
        XCTAssertGreaterThan(serverPort, 0)

        let dmRootCardData = try XCTUnwrap(mockMessaging.postedCards.first?.data)
        let dmRootCardObj = try XCTUnwrap(JSONSerialization.jsonObject(with: dmRootCardData) as? [String: Any])
        assertValidFeishuCard20Root(
            dmRootCardObj,
            cardName: "DMTopicRootWithWebTerminal",
            forbiddenTags: ["form", "input", "select_static", "checker", "collapsible_panel"],
            allowStandaloneButtons: true
        )
        let dmRootStr = String(decoding: dmRootCardData, as: UTF8.self)
        XCTAssertTrue(dmRootStr.contains("🖥 网页终端"), "TopicRootCard must expose the single 🖥 网页终端 entry button")
        XCTAssertTrue(dmRootStr.contains("⇄ 接力给其他智能体…"), "TopicRootCard must retain the Agent Relay button alongside 🖥 网页终端")
        XCTAssertTrue(dmRootStr.contains("📤 分享到群…"), "Editable TopicRootCard must expose the Share to Group entry button")
        XCTAssertFalse(dmRootStr.contains("?token="), "Even DM TopicRootCard must never embed a reusable ?token= URL so forwarding to groups cannot leak shell access")
        XCTAssertTrue(dmRootStr.contains("\"open_web_terminal\""))

        // Segment reply cards must still have ZERO buttons and ZERO forms
        let firstSegData = try XCTUnwrap(mockMessaging.repliedCards.first?.data)
        let firstSegObj = try XCTUnwrap(JSONSerialization.jsonObject(with: firstSegData) as? [String: Any])
        assertValidFeishuCard20Root(
            firstSegObj,
            cardName: "SegmentCardRemainsZeroButton",
            forbiddenTags: ["form", "input", "button", "select_static", "checker"]
        )

        // Clicking `🖥 网页终端` as Owner delivers a private 1-time `?ticket=` card to Owner's DM
        let dmWebClickResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_dm_web_ticket_1",
            openMessageID: dmBinding?.rootMessageID ?? "",
            openChatID: "oc_p2p_web",
            operatorOpenID: "ou_owner_web",
            value: ["op": "open_web_terminal", "block": dmBinding?.blockID ?? ""]
        )))
        XCTAssertEqual((dmWebClickResp?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(mockMessaging.postedCards.count, 2)
        let dmTicketCardObj = try XCTUnwrap(JSONSerialization.jsonObject(with: mockMessaging.postedCards[1].data) as? [String: Any])
        let writableURLString = try XCTUnwrap(Self.extractFirstOpenURL(from: dmTicketCardObj))
        XCTAssertTrue(writableURLString.contains("?ticket="), "Owner DM access card must use a one-time ?ticket= parameter")
        let writableURL = try XCTUnwrap(URL(string: writableURLString))
        XCTAssertTrue(coordinator.preferences.webTerminalBindAllInterfaces, "Web Terminal must bind LAN (0.0.0.0) by default")
        XCTAssertEqual(coordinator.webTerminalServer.bindAddress, "0.0.0.0")
        if let expectedLANHost = FeishuWebTerminalServer.primaryLANIPv4Address() {
            XCTAssertEqual(writableURL.host, expectedLANHost, "Web Terminal URL must advertise the primary LAN IPv4 rather than 127.0.0.1")
            XCTAssertNotEqual(writableURL.host, "127.0.0.1")
        }

        // Legacy saved preferences with the old `"webTerminalBindAllInterfaces": false` default must upgrade cleanly to LAN `true`, while explicit opt-out persists `false`.
        let legacyData = Data(#"{"format":"fugue-feishu-bridge-v1","enabled":true,"webTerminalBindAllInterfaces":false}"#.utf8)
        let migratedPrefs = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyData)
        XCTAssertTrue(migratedPrefs.webTerminalBindAllInterfaces, "Legacy false default must upgrade to LAN true")
        var optOutPrefs = migratedPrefs
        optOutPrefs.webTerminalBindAllInterfaces = false
        let roundTripOptOut = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(optOutPrefs))
        XCTAssertFalse(roundTripOptOut.webTerminalBindAllInterfaces, "Explicit opt-out via webTerminalLANEnabled must persist false")

        // 2. HTTP GET without token must reject with 403; HTTP HEAD preview must NOT burn the 1-time ticket; first GET returns 200 + Cookie + _wbWsQuery; second GET to same ?ticket= returns 403!
        let bareURL = try XCTUnwrap(URL(string: "http://\(writableURL.host ?? "127.0.0.1"):\(serverPort)/s/\(liveShellPane.id.uuidString.lowercased())"))
        let bareSessionCfg = URLSessionConfiguration.ephemeral
        bareSessionCfg.httpCookieAcceptPolicy = .never
        bareSessionCfg.connectionProxyDictionary = [:]
        let bareSession = URLSession(configuration: bareSessionCfg)
        let (_, bareResp) = try await bareSession.data(from: bareURL)
        XCTAssertEqual((bareResp as? HTTPURLResponse)?.statusCode, 403)

        var headReq = URLRequest(url: writableURL)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await bareSession.data(for: headReq)
        XCTAssertEqual((headResp as? HTTPURLResponse)?.statusCode, 200, "IM link preview HEAD must not burn the one-time ticket")

        let (htmlData, okResp) = try await bareSession.data(from: writableURL)
        let httpResp = try XCTUnwrap(okResp as? HTTPURLResponse)
        XCTAssertEqual(httpResp.statusCode, 200)
        XCTAssertEqual(httpResp.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(httpResp.value(forHTTPHeaderField: "Referrer-Policy"), "no-referrer")
        let setCookieHeader = try XCTUnwrap(httpResp.value(forHTTPHeaderField: "Set-Cookie"))
        XCTAssertTrue(setCookieHeader.contains("HttpOnly"))
        XCTAssertTrue(setCookieHeader.contains("fugue_wt_"))

        // Replaying or forwarding the burned `?ticket=` URL must be rejected with 403!
        let (_, replayResp) = try await bareSession.data(from: writableURL)
        XCTAssertEqual((replayResp as? HTTPURLResponse)?.statusCode, 403, "One-time ?ticket= must be burned after first HTTP GET")

        // Refreshing bare URL with the minted Cookie succeeds with 200!
        let cookiePair = String(setCookieHeader.split(separator: ";").first ?? "")
        var refreshReq = URLRequest(url: bareURL)
        refreshReq.setValue(cookiePair, forHTTPHeaderField: "Cookie")
        let (_, refreshResp) = try await bareSession.data(for: refreshReq)
        XCTAssertEqual((refreshResp as? HTTPURLResponse)?.statusCode, 200, "Desktop refresh with HttpOnly session cookie must succeed after URL ticket scrubbing")

        let htmlText = String(decoding: htmlData, as: UTF8.self)
        XCTAssertTrue(htmlText.contains("xterm.min.js"))
        XCTAssertTrue(htmlText.contains("id=\"toolbar-shell\""))
        XCTAssertTrue(htmlText.contains("id=\"mobile-input-bar\""))
        XCTAssertTrue(htmlText.contains("var hasToken=true;"))
        XCTAssertTrue(htmlText.contains("_WB_FONT_BASE=13"))
        XCTAssertTrue(htmlText.contains("_WB_FIXED_FONT_MAX=13.5"))
        XCTAssertFalse(htmlText.contains("_WB_FIXED_FONT_MAX=24"))
        XCTAssertTrue(htmlText.contains("#toolbar{width:80px"))
        XCTAssertTrue(htmlText.contains("#toolbar.collapsed{width:34px;height:34px"))
        XCTAssertTrue(htmlText.contains("var _toolbarUserCollapsed=true,_toolbarTemporaryCollapsed=false,_toolbarCollapsed=true;"))

        // Extract `_wbWsQuery` minted during one-time ticket redemption (`var _wbWsQuery="?token=...";`)
        let wsQueryRange = try XCTUnwrap(htmlText.range(of: #"var _wbWsQuery="\?token=[0-9a-f]+";"#, options: .regularExpression))
        let wsQuerySnippet = String(htmlText[wsQueryRange])
        let mintedQuery = String(wsQuerySnippet.dropFirst("var _wbWsQuery=\"".count).dropLast(2)) // "?token=..."
        // The owner's writable link is a workspace session: the page carries its navigation token.
        let mintedToken = String(mintedQuery.dropFirst("?token=".count))
        XCTAssertTrue(htmlText.contains("var NAV=\"\(mintedToken)\";"), "Owner writable link enables workspace navigation")
        var navReq = URLRequest(url: URL(string: "http://127.0.0.1:\(serverPort)/s/\(liveShellPane.id.uuidString.lowercased())/nav")!)
        navReq.setValue(mintedToken, forHTTPHeaderField: "X-Fugue-Token")
        let (_, navResp) = try await bareSession.data(for: navReq)
        XCTAssertEqual((navResp as? HTTPURLResponse)?.statusCode, 200)

        // 3. Real RFC 6455 WebSocket interactive session: verify Frame 1 auth, ANSI snapshot, and live bidirectional PTY I/O!
        let wsWriteResult = try await Task.detached {
            try Self.exerciseWebSocketSession(
                port: serverPort,
                requestTarget: "/s/\(liveShellPane.id.uuidString.lowercased())/\(mintedQuery)",
                inputCommand: "echo LIVE_WS_EXEC_777\r",
                expectedSubstring: "LIVE_WS_EXEC_777"
            )
        }.value

        XCTAssertEqual(wsWriteResult.firstFrame, #"{"botmux":"terminal.write","write":true}"#)
        XCTAssertTrue(wsWriteResult.combinedOutput.contains("SEED_READY_42"), "Initial snapshot must include prior viewport content")
        XCTAssertTrue(wsWriteResult.combinedOutput.contains("\u{1B}[0;32m"), "Initial snapshot must preserve SGR ANSI foreground colors")
        XCTAssertTrue(wsWriteResult.combinedOutput.contains("LIVE_WS_EXEC_777"), "Masked client input frame must execute in TerminalPane and stream live PTY output back")

        // 4. Toggling `allowInboundControl = false` updates TopicRootCard to a read-only `?viewToken=` link and blocks WS input
        coordinator.updatePreferences { $0.allowInboundControl = false }
        let patchDeadline = Date().addingTimeInterval(2.0)
        while !mockMessaging.patchedCards.contains(where: {
            $0.messageID == dmBinding?.rootMessageID &&
            String(decoding: $0.data, as: UTF8.self).contains("viewToken=")
        }) && Date() < patchDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let roRootPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == dmBinding?.rootMessageID })
        let roRootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: roRootPatch.data) as? [String: Any])
        let viewURLString = try XCTUnwrap(Self.extractFirstOpenURL(from: roRootObj))
        let viewURL = try XCTUnwrap(URL(string: viewURLString))
        XCTAssertTrue(viewURLString.contains("viewToken="))
        let (_, navAfterOff) = try await bareSession.data(for: navReq)
        XCTAssertEqual((navAfterOff as? HTTPURLResponse)?.statusCode, 403, "Turning remote control off ends workspace sessions")

        let wsReadOnlyResult = try await Task.detached {
            try Self.exerciseWebSocketSession(
                port: serverPort,
                requestTarget: "/s/\(liveShellPane.id.uuidString.lowercased())/?\(viewURL.query ?? "")",
                inputCommand: "echo FORBIDDEN_RO_999\r",
                expectedSubstring: nil
            )
        }.value
        XCTAssertEqual(wsReadOnlyResult.firstFrame, #"{"botmux":"terminal.write","write":false}"#)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(liveShellPane.capture().contains("FORBIDDEN_RO_999"), "Read-only viewToken WebSocket must never write input to PTY")

        // 5. Group Chat (`chat_id`) with `allowInboundControl = true`: keeps writable token out of group card, delivers privately to owner DM!
        coordinator.unbindPane(liveShellPane.id)
        var postUnbindReq = URLRequest(url: bareURL)
        postUnbindReq.setValue(cookiePair, forHTTPHeaderField: "Cookie")
        let (_, revokedResp) = try await bareSession.data(for: postUnbindReq)
        XCTAssertEqual((revokedResp as? HTTPURLResponse)?.statusCode, 403, "Unbinding pane must immediately revoke issued web terminal session tokens")

        mockMessaging.postedCards.removeAll()
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_web_1",
            appSecret: "sec_web_1",
            targetID: "oc_team_group_1",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_web"
        ))

        let groupBinding = try await coordinator.syncPaneInternal(
            pane: liveShellPane,
            in: model,
            force: true,
            allowCreateTopic: true
        )
        let groupRootData = try XCTUnwrap(mockMessaging.postedCards.first?.data)
        let groupRootStr = String(decoding: groupRootData, as: UTF8.self)
        XCTAssertFalse(groupRootStr.contains("?token="), "Shared group chat TopicRootCard must never leak writable token")
        XCTAssertFalse(groupRootStr.contains("?ticket="), "Shared group chat TopicRootCard must never leak one-time ticket")
        XCTAssertTrue(groupRootStr.contains("\"open_web_terminal\""))

        // Non-owner click in group chat is rejected
        let intruderResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_web_intruder",
            openMessageID: groupBinding?.rootMessageID ?? "",
            openChatID: "oc_team_group_1",
            operatorOpenID: "ou_other_member",
            value: ["op": "open_web_terminal", "block": groupBinding?.blockID ?? ""]
        )))
        XCTAssertEqual((intruderResp?["toast"] as? [String: Any])?["type"] as? String, "warning")
        XCTAssertEqual(mockMessaging.postedCards.count, 1, "Non-owner must not trigger private DM token delivery")

        // Paired owner click in group chat delivers one-time writable `?ticket=` card privately to owner's DM (`open_id`)
        let ownerResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_web_owner",
            openMessageID: groupBinding?.rootMessageID ?? "",
            openChatID: "oc_team_group_1",
            operatorOpenID: "ou_owner_web",
            value: ["op": "open_web_terminal", "block": groupBinding?.blockID ?? ""]
        )))
        XCTAssertEqual((ownerResp?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(mockMessaging.postedCards.count, 2)
        let dmDelivery = mockMessaging.postedCards[1]
        XCTAssertEqual(dmDelivery.receiveID, "ou_owner_web")
        XCTAssertEqual(dmDelivery.receiveType, "open_id")
        let dmDeliveryObj = try XCTUnwrap(JSONSerialization.jsonObject(with: dmDelivery.data) as? [String: Any])
        assertValidFeishuCard20Root(dmDeliveryObj, cardName: "WebTerminalPrivateDMCard", allowStandaloneButtons: true)
        XCTAssertTrue(String(decoding: dmDelivery.data, as: UTF8.self).contains("?ticket="))
    }

    static func extractFirstOpenURL(from node: [String: Any]) -> String? {
        if let behaviors = node["behaviors"] as? [[String: Any]] {
            for b in behaviors where (b["type"] as? String) == "open_url" {
                if let u = b["default_url"] as? String, !u.isEmpty {
                    return u
                }
            }
        }
        if let body = node["body"] as? [String: Any], let found = extractFirstOpenURL(from: body) {
            return found
        }
        if let elements = node["elements"] as? [[String: Any]] {
            for el in elements {
                if let found = extractFirstOpenURL(from: el) { return found }
            }
        }
        if let columns = node["columns"] as? [[String: Any]] {
            for col in columns {
                if let found = extractFirstOpenURL(from: col) { return found }
            }
        }
        return nil
    }

    static func exerciseWebSocketSession(
        port: UInt16,
        requestTarget: String,
        inputCommand: String,
        expectedSubstring: String?
    ) throws -> (firstFrame: String, combinedOutput: String) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw URLError(.cannotConnectToHost) }
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr)

        let connected = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw URLError(.cannotConnectToHost) }

        let request = [
            "GET \(requestTarget) HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            "Sec-WebSocket-Version: 13",
            "",
            ""
        ].joined(separator: "\r\n")
        let reqBytes = Array(request.utf8)
        _ = Darwin.write(fd, reqBytes, reqBytes.count)

        var buffer = Data()
        let sep = Data("\r\n\r\n".utf8)
        var scratch = [UInt8](repeating: 0, count: 4096)
        while buffer.range(of: sep) == nil {
            let n = Darwin.read(fd, &scratch, scratch.count)
            guard n > 0 else { throw URLError(.badServerResponse) }
            buffer.append(contentsOf: scratch.prefix(n))
        }
        let headerRange = buffer.range(of: sep)!
        let headerStr = String(decoding: buffer[..<headerRange.upperBound], as: UTF8.self)
        guard headerStr.hasPrefix("HTTP/1.1 101 ") else {
            throw URLError(.userAuthenticationRequired)
        }
        buffer = Data(buffer[headerRange.upperBound...])

        func readNextFrame() -> String? {
            func fill(_ count: Int) -> Bool {
                while buffer.count < count {
                    let n = Darwin.read(fd, &scratch, scratch.count)
                    if n <= 0 { return false }
                    buffer.append(contentsOf: scratch.prefix(n))
                }
                return true
            }
            guard fill(2) else { return nil }
            let opcode = buffer[buffer.startIndex] & 0x0F
            var len = Int(buffer[buffer.startIndex + 1] & 0x7F)
            var hLen = 2
            if len == 126 {
                hLen += 2
                guard fill(hLen) else { return nil }
                len = (Int(buffer[buffer.startIndex + 2]) << 8) | Int(buffer[buffer.startIndex + 3])
            } else if len == 127 {
                hLen += 8
                guard fill(hLen) else { return nil }
                var l64: UInt64 = 0
                for i in 0..<8 { l64 = (l64 << 8) | UInt64(buffer[buffer.startIndex + 2 + i]) }
                len = Int(l64)
            }
            guard fill(hLen + len) else { return nil }
            let payload = buffer.subdata(in: (buffer.startIndex + hLen)..<(buffer.startIndex + hLen + len))
            buffer = Data(buffer.dropFirst(hLen + len))
            if opcode == 0x8 { return nil }
            return String(decoding: payload, as: UTF8.self)
        }

        func sendMaskedText(_ jsonString: String) {
            let raw = Array(jsonString.utf8)
            let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
            var frame = Data()
            frame.append(0x81)
            if raw.count < 126 {
                frame.append(0x80 | UInt8(raw.count))
            } else {
                frame.append(0x80 | 126)
                var be = UInt16(raw.count).bigEndian
                withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
            }
            frame.append(contentsOf: mask)
            for (i, b) in raw.enumerated() {
                frame.append(b ^ mask[i & 3])
            }
            frame.withUnsafeBytes { ptr in
                _ = Darwin.write(fd, ptr.baseAddress!, ptr.count)
            }
        }

        let firstFrame = readNextFrame() ?? ""
        var combined = ""
        // Drain bootstrap frames (mobile_input_mode / OSC 1989 / initial snapshot)
        for _ in 0..<2 {
            if let f = readNextFrame() {
                combined += f
            }
        }
        var shortTimeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &shortTimeout, socklen_t(MemoryLayout<timeval>.size))
        while let extra = readNextFrame() {
            combined += extra
        }

        let jsonObj: [String: Any] = ["type": "input", "data": inputCommand]
        if let jsonData = try? JSONSerialization.data(withJSONObject: jsonObj),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            sendMaskedText(jsonStr)
        }

        let deadline = Date().addingTimeInterval(expectedSubstring == nil ? 0.35 : 3.0)
        while Date() < deadline {
            if let target = expectedSubstring, combined.contains(target) {
                break
            }
            if let chunk = readNextFrame() {
                combined += chunk
            }
        }

        // Polite close frame
        let closeFrame: [UInt8] = [0x88, 0x80, 0x01, 0x02, 0x03, 0x04]
        _ = Darwin.write(fd, closeFrame, closeFrame.count)
        return (firstFrame, combined)
    }

    func containsTag(_ targetTag: String, in node: [String: Any]) -> Bool {
        if (node["tag"] as? String) == targetTag { return true }
        if let body = node["body"] as? [String: Any], containsTag(targetTag, in: body) { return true }
        if let elements = node["elements"] as? [[String: Any]], elements.contains(where: { containsTag(targetTag, in: $0) }) {
            return true
        }
        if let columns = node["columns"] as? [[String: Any]], columns.contains(where: { containsTag(targetTag, in: $0) }) {
            return true
        }
        return false
    }

    func assertValidFeishuCard20Root(
        _ root: [String: Any],
        cardName: String,
        forbiddenTags: Set<String> = [],
        allowStandaloneButtons: Bool = false
    ) {
        let allowedRoot: Set<String> = ["schema", "config", "body"]
        XCTAssertTrue(Set(root.keys).isSubset(of: allowedRoot), "\(cardName) ROOT has unknown keys: \(Set(root.keys).subtracting(allowedRoot))")
        XCTAssertEqual(root["schema"] as? String, "2.0", "\(cardName) must use schema 2.0")

        if let config = root["config"] as? [String: Any] {
            let allowedConfig: Set<String> = ["width_mode", "compact_width", "wide_screen_mode", "update_multi", "summary", "style"]
            XCTAssertTrue(Set(config.keys).isSubset(of: allowedConfig), "\(cardName) config has unknown keys: \(Set(config.keys).subtracting(allowedConfig))")
            XCTAssertEqual(config["width_mode"] as? String, "fill", "\(cardName) config.width_mode must be 'fill' for full-width Card 2.0")
            XCTAssertEqual(config["update_multi"] as? Bool, true, "\(cardName) config.update_multi must be true for Card 2.0")
        }

        guard let body = root["body"] as? [String: Any] else {
            XCTFail("\(cardName) missing body")
            return
        }
        let allowedBody: Set<String> = ["direction", "horizontal_spacing", "vertical_spacing", "padding", "elements"]
        XCTAssertTrue(Set(body.keys).isSubset(of: allowedBody), "\(cardName) body has unknown keys: \(Set(body.keys).subtracting(allowedBody))")

        guard let elements = body["elements"] as? [[String: Any]], !elements.isEmpty else {
            XCTFail("\(cardName) body.elements must be non-empty")
            return
        }
        for (idx, element) in elements.enumerated() {
            assertValidFeishuCard20Element(
                element,
                path: "\(cardName) -> ROOT -> body -> elements[\(idx)]",
                forbiddenTags: forbiddenTags,
                insideForm: false,
                allowStandaloneButtons: allowStandaloneButtons
            )
        }
    }

    func assertValidFeishuCard20Element(
        _ node: [String: Any],
        path: String,
        forbiddenTags: Set<String>,
        insideForm: Bool,
        allowStandaloneButtons: Bool = false
    ) {
        guard let tag = node["tag"] as? String else {
            XCTFail("\(path) missing tag")
            return
        }
        XCTAssertFalse(forbiddenTags.contains(tag), "\(path) must not contain forbidden tag '\(tag)'")
        let keys = Set(node.keys)

        switch tag {
        case "markdown":
            let allowed: Set<String> = ["tag", "element_id", "content", "text_size", "text_align", "margin"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: markdown) unknown property: \(keys.subtracting(allowed))")

        case "hr":
            let allowed: Set<String> = ["tag", "element_id", "margin"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: hr) unknown property: \(keys.subtracting(allowed))")

        case "collapsible_panel":
            let allowed: Set<String> = [
                "tag", "element_id", "expanded", "background_color", "direction",
                "vertical_spacing", "horizontal_spacing", "padding", "margin",
                "header", "border", "elements"
            ]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: collapsible_panel) unknown property: \(keys.subtracting(allowed))")
            guard let header = node["header"] as? [String: Any] else {
                XCTFail("\(path)(tag: collapsible_panel) requires header object")
                return
            }
            let allowedHeader: Set<String> = [
                "title", "vertical_align", "padding", "background_color",
                "icon", "icon_position", "icon_expanded_angle"
            ]
            XCTAssertTrue(Set(header.keys).isSubset(of: allowedHeader), "\(path)(tag: collapsible_panel) header has unknown property")
            guard let headerTitle = header["title"] as? [String: Any],
                  let titleTag = headerTitle["tag"] as? String,
                  titleTag == "plain_text" || titleTag == "markdown",
                  !(headerTitle["content"] as? String ?? "").isEmpty else {
                XCTFail("\(path)(tag: collapsible_panel) header.title must have plain_text or markdown tag and non-empty content")
                return
            }
            if let border = node["border"] as? [String: Any] {
                let allowedBorder: Set<String> = ["color", "corner_radius"]
                XCTAssertTrue(Set(border.keys).isSubset(of: allowedBorder), "\(path)(tag: collapsible_panel) border has unknown property")
            }
            let children = (node["elements"] as? [[String: Any]]) ?? []
            XCTAssertFalse(children.isEmpty, "\(path)(tag: collapsible_panel) must contain elements")
            for (eIdx, child) in children.enumerated() {
                assertValidFeishuCard20Element(
                    child,
                    path: "\(path)(tag: collapsible_panel) -> elements[\(eIdx)]",
                    forbiddenTags: forbiddenTags.union(["form"]),
                    insideForm: insideForm,
                    allowStandaloneButtons: allowStandaloneButtons
                )
            }

        case "column_set":
            // Strictly forbids `padding` on `column_set` (Feishu ErrCode 200621)!
            let allowed: Set<String> = ["tag", "element_id", "flex_mode", "background_style", "horizontal_spacing", "margin", "columns"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: column_set) unknown property: \(keys.subtracting(allowed))")
            let columns = (node["columns"] as? [[String: Any]]) ?? []
            XCTAssertFalse(columns.isEmpty, "\(path)(tag: column_set) must have columns")
            for (cIdx, col) in columns.enumerated() {
                assertValidFeishuCard20Element(
                    col,
                    path: "\(path)(tag: column_set) -> columns[\(cIdx)]",
                    forbiddenTags: forbiddenTags,
                    insideForm: insideForm,
                    allowStandaloneButtons: allowStandaloneButtons
                )
            }

        case "column":
            let allowed: Set<String> = ["tag", "element_id", "width", "weight", "vertical_align", "vertical_spacing", "padding", "margin", "background_style", "elements"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: column) unknown property: \(keys.subtracting(allowed))")
            let children = (node["elements"] as? [[String: Any]]) ?? []
            for (eIdx, child) in children.enumerated() {
                assertValidFeishuCard20Element(
                    child,
                    path: "\(path)(tag: column) -> elements[\(eIdx)]",
                    forbiddenTags: forbiddenTags,
                    insideForm: insideForm,
                    allowStandaloneButtons: allowStandaloneButtons
                )
            }

        case "form":
            XCTAssertFalse(insideForm, "\(path): nested form is forbidden in Feishu Card 2.0")
            let allowed: Set<String> = ["tag", "element_id", "name", "direction", "vertical_spacing", "horizontal_spacing", "padding", "margin", "elements"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: form) unknown property: \(keys.subtracting(allowed))")
            XCTAssertFalse((node["name"] as? String ?? "").isEmpty, "\(path)(tag: form) requires name")
            let children = (node["elements"] as? [[String: Any]]) ?? []
            XCTAssertFalse(children.isEmpty, "\(path)(tag: form) must contain elements")
            for (eIdx, child) in children.enumerated() {
                assertValidFeishuCard20Element(
                    child,
                    path: "\(path)(tag: form) -> elements[\(eIdx)]",
                    forbiddenTags: forbiddenTags,
                    insideForm: true,
                    allowStandaloneButtons: allowStandaloneButtons
                )
            }

        case "input":
            XCTAssertTrue(insideForm, "\(path): input must be placed inside form")
            let allowed: Set<String> = ["tag", "element_id", "name", "input_type", "width", "max_length", "margin", "placeholder", "rows", "auto_resize", "max_rows", "default_value", "label", "label_position", "required", "disabled"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: input) unknown property: \(keys.subtracting(allowed))")
            XCTAssertFalse((node["name"] as? String ?? "").isEmpty, "\(path)(tag: input) requires name")
            if let maxLen = node["max_length"] as? Int {
                XCTAssertTrue((1...1000).contains(maxLen), "\(path)(tag: input) max_length \(maxLen) must be within 1...1000")
            }

        case "select_static":
            let allowed: Set<String> = ["tag", "element_id", "name", "behaviors", "width", "margin", "placeholder", "initial_option", "options", "required", "disabled"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: select_static) unknown property: \(keys.subtracting(allowed))")
            XCTAssertFalse((node["name"] as? String ?? "").isEmpty, "\(path)(tag: select_static) requires name")
            let opts = (node["options"] as? [[String: Any]]) ?? []
            XCTAssertFalse(opts.isEmpty, "\(path)(tag: select_static) requires non-empty options")

        case "checker":
            XCTAssertTrue(insideForm, "\(path): checker must be placed inside form")
            let allowed: Set<String> = ["tag", "element_id", "name", "text", "checked", "disabled", "margin"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: checker) unknown property: \(keys.subtracting(allowed))")
            XCTAssertFalse((node["name"] as? String ?? "").isEmpty, "\(path)(tag: checker) requires name")
            XCTAssertNotNil(node["checked"] as? Bool, "\(path)(tag: checker) requires boolean checked")

        case "button":
            if !insideForm {
                XCTAssertTrue(allowStandaloneButtons, "\(path): standalone buttons are only permitted on Launcher cards")
            }
            let allowed: Set<String> = ["tag", "element_id", "text", "type", "width", "size", "margin", "behaviors", "name", "form_action_type", "icon", "disabled"]
            XCTAssertTrue(keys.isSubset(of: allowed), "\(path)(tag: button) unknown property: \(keys.subtracting(allowed))")
            if insideForm {
                XCTAssertFalse((node["name"] as? String ?? "").isEmpty, "\(path)(tag: button inside form) requires name")
                XCTAssertEqual(node["form_action_type"] as? String, "submit", "\(path)(tag: button inside form) must be submit")
            }

        default:
            XCTFail("\(path) unexpected tag: \(tag)")
        }
    }

    @MainActor
    func testThreeTierPermissionModelGrantQuotaExpiryAndRevoke() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: "研发群",
            chatMode: "group",
            botOpenID: "ou_fugue_bot"
        )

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
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in "Codex ready\n" }
        var deliveredPrompts: [(paneID: UUID, text: String)] = []
        coordinator.textDeliveryObserver = { id, text, _ in
            deliveredPrompts.append((id, text))
        }

        // 1. Auto-pairing from a Group Chat MUST lock `ownerOpenID` to the pairing sender, after the
        //    Mac's user has confirmed who that is.
        var pairingRequests: [FeishuOwnerPairingRequest] = []
        coordinator.ownerPairingConfirmation = { request in
            pairingRequests.append(request)
            return true
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_perm_1",
            appSecret: "sec_perm_1",
            targetID: "",
            receiveIDType: .chatID,
            allowInboundControl: true
        ))

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_pair_grp_1",
            messageID: "om_pair_grp_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_owner_locked",
            text: "hi",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_fugue_bot", name: "Fugue")]
        )))
        XCTAssertEqual(coordinator.preferences.trimmedTargetID, "oc_group_perm")
        XCTAssertEqual(coordinator.preferences.trimmedOwnerOpenID, "ou_owner_locked", "Group auto-pair must lock ownerOpenID")
        XCTAssertEqual(pairingRequests.map(\.openID), ["ou_owner_locked"])
        XCTAssertEqual(pairingRequests.first?.isDirectMessage, false)
        XCTAssertEqual(pairingRequests.first?.chatID, "oc_group_perm")

        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        mockMessaging.postedCards.removeAll()
        mockMessaging.repliedCards.removeAll()

        // 2. Ungranted L0 colleague (`ou_alice`) in the same group is blocked from replying in thread, creating sessions, and opening web terminal
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_unauth_reply",
            messageID: "om_alice_1",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "unauthorized prompt"
        )))
        XCTAssertTrue(deliveredPrompts.isEmpty, "L0 guest must not be able to send prompts in bound thread")

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_unauth_new",
            messageID: "om_alice_2",
            rootID: nil,
            parentID: nil,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "create session",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_fugue_bot", name: "Fugue")]
        )))
        XCTAssertTrue(mockMessaging.postedCards.isEmpty, "L0 guest must not trigger SessionLauncherCard")

        let guestWebBlocked = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_guest_web_blocked",
            openMessageID: binding.rootMessageID,
            openChatID: "oc_group_perm",
            operatorOpenID: "ou_bob_guest",
            value: ["op": "open_web_terminal", "block": binding.blockID]
        )))
        XCTAssertEqual((guestWebBlocked?["toast"] as? [String: Any])?["type"] as? String, "warning")

        // Enabling `allowGuestReadOnlyWebTerminal` lets L0 guest get ONLY a read-only `?viewToken=` link
        coordinator.updatePreferences { $0.allowGuestReadOnlyWebTerminal = true }
        let guestWebRO = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_guest_web_ro",
            openMessageID: binding.rootMessageID,
            openChatID: "oc_group_perm",
            operatorOpenID: "ou_bob_guest",
            value: ["op": "open_web_terminal", "block": binding.blockID]
        )))
        XCTAssertEqual((guestWebRO?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(mockMessaging.postedCards.last?.receiveID, "ou_bob_guest")
        let bobCardStr = String(decoding: mockMessaging.postedCards.last?.data ?? Data(), as: UTF8.self)
        XCTAssertTrue(bobCardStr.contains("?viewToken="), "Guest web terminal link must be strictly read-only (?viewToken=)")
        XCTAssertFalse(bobCardStr.contains("?ticket="))
        XCTAssertFalse(bobCardStr.contains("?token="))
        coordinator.updatePreferences { $0.allowGuestReadOnlyWebTerminal = false }
        mockMessaging.postedCards.removeAll()

        // 3. Owner grants Alice L1 collaborator access with quota = 2 messages and duration = 1h (`/grant @Alice 2 1h`)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_grant_alice",
            messageID: "om_grant_1",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_owner_locked",
            text: "/grant 2 1h",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_alice", name: "Alice")]
        )))
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.count, 1)
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.granteeOpenID, "ou_alice")
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.remainingMessages, 2)
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.scope, .topic)

        // Alice (L1 Collaborator) clicking `🖥 网页终端` gets a read-only `?viewToken=` link in her DM (never writable!)
        let aliceWebResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_alice_web_ro",
            openMessageID: binding.rootMessageID,
            openChatID: "oc_group_perm",
            operatorOpenID: "ou_alice",
            value: ["op": "open_web_terminal", "block": binding.blockID]
        )))
        XCTAssertEqual((aliceWebResp?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(mockMessaging.postedCards.last?.receiveID, "ou_alice")
        let aliceWebStr = String(decoding: mockMessaging.postedCards.last?.data ?? Data(), as: UTF8.self)
        XCTAssertTrue(aliceWebStr.contains("?viewToken="), "L1 collaborator must receive read-only ?viewToken=, never shell write")
        XCTAssertFalse(aliceWebStr.contains("?ticket="))

        // Alice (L1 Collaborator) is still forbidden from Agent Relay card button & top-level `@bot` session creation & `/grant`
        let aliceRelayAttempt = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_alice_relay_blocked",
            openMessageID: binding.rootMessageID,
            openChatID: "oc_group_perm",
            operatorOpenID: "ou_alice",
            value: ["op": "open_relay_launcher", "block": binding.blockID]
        )))
        XCTAssertEqual((aliceRelayAttempt?["toast"] as? [String: Any])?["type"] as? String, "warning")

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_escalate_blocked",
            messageID: "om_alice_esc",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "/grant all"
        )))
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.count, 1, "L1 collaborator must not be able to run /grant")
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.remainingMessages, 2, "Blocked slash command must not consume message quota")

        // Alice sends 2 allowed prompts -> quota decrements 2 -> 1 -> exhausted, and 3rd prompt is blocked!
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_prompt_1",
            messageID: "om_alice_p1",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "请帮我看一下报错堆栈"
        )))
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].text, "请帮我看一下报错堆栈")
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.remainingMessages, 1)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_prompt_2",
            messageID: "om_alice_p2",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "再跑一下单元测试"
        )))
        XCTAssertEqual(deliveredPrompts.count, 2)
        XCTAssertTrue(coordinator.preferences.collaboratorGrants.isEmpty, "Exhausted quota grant must be pruned automatically")

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_prompt_3_over_quota",
            messageID: "om_alice_p3",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_alice",
            text: "超额的第三条指令"
        )))
        XCTAssertEqual(deliveredPrompts.count, 2, "3rd prompt after 2-message quota must be rejected")

        // 4. Granting and immediately revoking via `/ungrant` works cleanly
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_grant_bob",
            messageID: "om_grant_bob",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_owner_locked",
            text: "/grant ou_bob_collab"
        )))
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.count, 1)

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_ungrant_bob",
            messageID: "om_ungrant_bob",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_group_perm",
            chatType: "group",
            senderOpenID: "ou_owner_locked",
            text: "/ungrant ou_bob_collab"
        )))
        XCTAssertTrue(coordinator.preferences.collaboratorGrants.isEmpty, "/ungrant must immediately revoke collaborator access")
    }

    @MainActor
    func testRevokingCollaboratorsOrGuestViewEndsTheirReadOnlyWebTerminalLinks() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: "研发群",
            chatMode: "group",
            botOpenID: "ou_fugue_bot"
        )
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        // A process named after the agent: a title alone no longer makes a pane an agent pane.
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("codex")))
        try await waitForProcess(in: pane)
        pane.title = "codex"
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in "Codex ready\n" }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_view_revoke",
            appSecret: "sec_view_revoke",
            targetID: "oc_group_view",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_view"
        ))
        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        let server = coordinator.webTerminalServer

        var eventCounter = 0
        func ownerSays(_ text: String, mentions: [FeishuMessageMention] = []) async {
            eventCounter += 1
            _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_view_owner_\(eventCounter)",
                messageID: "om_view_owner_\(eventCounter)",
                rootID: binding.rootMessageID,
                parentID: binding.rootMessageID,
                chatID: "oc_group_view",
                chatType: "group",
                senderOpenID: "ou_owner_view",
                text: text,
                mentions: mentions
            )))
        }
        /// Clicks "Web Terminal" as `openID` and returns the view token DMed to them.
        func openWebTerminal(as openID: String) async throws -> String {
            eventCounter += 1
            mockMessaging.postedCards.removeAll()
            let response = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
                eventID: "evt_view_open_\(eventCounter)",
                openMessageID: binding.rootMessageID,
                openChatID: "oc_group_view",
                operatorOpenID: openID,
                value: ["op": "open_web_terminal", "block": binding.blockID]
            )))
            XCTAssertEqual((response?["toast"] as? [String: Any])?["type"] as? String, "success")
            XCTAssertEqual(mockMessaging.postedCards.last?.receiveID, openID)
            let card = String(decoding: mockMessaging.postedCards.last?.data ?? Data(), as: UTF8.self)
            let match = try XCTUnwrap(card.range(of: #"viewToken=[A-Za-z0-9_\-]+"#, options: .regularExpression), card)
            return String(card[match].dropFirst("viewToken=".count))
        }
        func isValid(_ token: String) -> Bool {
            server.validateToken(token, paneID: pane.id, requireWritable: false)
        }

        // Two collaborators and a guest each get their own read-only link for the same pane.
        await ownerSays("/grant", mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_alice", name: "Alice")])
        await ownerSays("/grant 1h", mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_carol", name: "Carol")])
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.count, 2)
        coordinator.updatePreferences { $0.allowGuestReadOnlyWebTerminal = true }

        let aliceToken = try await openWebTerminal(as: "ou_alice")
        let carolToken = try await openWebTerminal(as: "ou_carol")
        let guestToken = try await openWebTerminal(as: "ou_bob_guest")
        XCTAssertEqual(Set([aliceToken, carolToken, guestToken]).count, 3, "Viewers must not share one view token")
        let aliceAgain = try await openWebTerminal(as: "ou_alice")
        XCTAssertEqual(aliceAgain, aliceToken, "A collaborator keeps one token per pane")
        XCTAssertTrue(isValid(aliceToken) && isValid(carolToken) && isValid(guestToken))

        // Carol's grant lasts an hour, so her link cannot outlive it.
        let carolExpiry = try XCTUnwrap(server.grants[carolToken]?.expiresAt)
        XCTAssertLessThanOrEqual(carolExpiry.timeIntervalSinceNow, 3600)
        XCTAssertGreaterThan(try XCTUnwrap(server.grants[aliceToken]?.expiresAt).timeIntervalSinceNow, 3600 * 23)

        // /revoke ends that collaborator's link at once; the guest opening a link afterwards does
        // not bring it back or extend it.
        await ownerSays("/revoke", mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_alice", name: "Alice")])
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.map(\.granteeOpenID), ["ou_carol"])
        XCTAssertFalse(isValid(aliceToken), "/revoke must invalidate the collaborator's view token")
        let guestAgain = try await openWebTerminal(as: "ou_bob_guest")
        XCTAssertEqual(guestAgain, guestToken)
        XCTAssertFalse(isValid(aliceToken))
        XCTAssertTrue(isValid(carolToken) && isValid(guestToken))

        // Turning guest viewing off ends guest links and leaves collaborators alone.
        coordinator.updatePreferences { $0.allowGuestReadOnlyWebTerminal = false }
        XCTAssertFalse(isValid(guestToken), "Turning guest view off must invalidate guest view tokens")
        XCTAssertTrue(isValid(carolToken))

        // Revoke All (Settings) ends the rest.
        coordinator.revokeAllCollaboratorGrants()
        XCTAssertTrue(coordinator.preferences.collaboratorGrants.isEmpty)
        XCTAssertFalse(isValid(carolToken), "Revoke All must invalidate collaborators' view tokens")
    }

    @MainActor
    func testCrossGroupQuoteForwardAndLiveTopicShareMigration() async throws {
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: "p2p",
            botOpenID: "ou_fugue_bot"
        )
        mockMessaging.discoveredChatsToReturn = [
            FeishuDiscoveredChat(id: "oc_group_alpha", name: "客户端研发群"),
            FeishuDiscoveredChat(id: "oc_group_beta", name: "线上值班群")
        ]

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let sourcePane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        sourcePane.title = "claude"
        try await waitForProcess(in: sourcePane)

        var spawnedCommands: [String] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { pane in
            pane.id == sourcePane.id ? "⏺ Fixed crash in CrashHandler.swift\n" : ""
        }
        coordinator.paneSpawner = { session, cwd, label in
            session.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.textDeliveryObserver = { _, text, _ in
            spawnedCommands.append(text)
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_cross_grp",
            appSecret: "sec_cross_grp",
            targetID: "ou_owner_main",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_main",
            defaultLauncherAgent: "codex"
        ))

        // 1. In another group (`oc_group_beta`), Owner quotes a `merge_forward` bug discussion (`om_forwarded_bundle`) + `@Fugue`
        mockMessaging.snapshotsByMessageID["om_forwarded_bundle"] = FeishuQuotedMessageSnapshot(
            messageID: "om_forwarded_bundle",
            msgType: "merge_forward",
            embeddedPaneID: nil,
            extractedText: "张三: 升级 iOS 18 后冷启动偶现死锁\n李四: 堆栈卡在 AudioSession 初始化"
        )

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_quote_forward_1",
            messageID: "om_quote_reply_1",
            rootID: "om_forwarded_bundle",
            parentID: "om_forwarded_bundle",
            chatID: "oc_group_beta",
            chatType: "group",
            senderOpenID: "ou_owner_main",
            text: "请结合这段聊天记录定位死锁原因",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_fugue_bot", name: "Fugue")]
        )))

        XCTAssertEqual(mockMessaging.postedCards.count, 1, "Quoting an unbound message + @bot in Group B must post SessionLauncherCard in Group B")
        let quoteLauncher = mockMessaging.postedCards[0]
        XCTAssertEqual(quoteLauncher.receiveID, "oc_group_beta")
        XCTAssertEqual(quoteLauncher.receiveType, "chat_id")
        let quoteLauncherStr = String(decoding: quoteLauncher.data, as: UTF8.self)
        XCTAssertTrue(quoteLauncherStr.contains("升级 iOS 18 后冷启动偶现死锁"), "SessionLauncherCard must preview extracted merge_forward context")
        XCTAssertTrue(quoteLauncherStr.contains("请结合这段聊天记录定位死锁原因"))

        // Submitting the quote-backed launcher puts the quoted context, then the task, into the launched agent's first prompt, in English whatever the UI language.
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_quote_launcher_submit",
            openMessageID: quoteLauncher.id,
            openChatID: "oc_group_beta",
            operatorOpenID: "ou_owner_main",
            value: ["op": "launcher_submit"],
            formValue: ["prompt": "请结合这段聊天记录定位死锁原因"]
        )))
        let launchedWithQuote = try XCTUnwrap(spawnedCommands.last)
        let extractedQuoteLaunch = try extractLaunchPromptFile(from: launchedWithQuote)
        XCTAssertEqual(
            extractedQuoteLaunch.contents,
            "[Quoted/forwarded Feishu context]\n张三: 升级 iOS 18 后冷启动偶现死锁\n李四: 堆栈卡在 AudioSession 初始化\n\n[Task instructions]\n请结合这段聊天记录定位死锁原因"
        )
        XCTAssertEqual(
            FeishuBridgeTopicSharing.quotedLaunchPrompt(quoted: "the build fails on CI", prompt: ""),
            "[Quoted/forwarded Feishu context]\nthe build fails on CI\n\nRead the context above, then analyze it and handle it.",
            "with no instructions, the agent is asked to handle the context"
        )

        // 2. Forwarding a Fugue card carrying live `block:<sourcePane.id>` to `oc_group_alpha` and quoting it + `@Fugue` opens Agent Relay Launcher!
        mockMessaging.postedCards.removeAll()
        mockMessaging.snapshotsByMessageID["om_forwarded_fugue_card"] = FeishuQuotedMessageSnapshot(
            messageID: "om_forwarded_fugue_card",
            msgType: "interactive",
            embeddedPaneID: sourcePane.id,
            extractedText: "Claude Code · CrashHandler.swift"
        )

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_quote_live_card",
            messageID: "om_quote_live_reply",
            rootID: "om_forwarded_fugue_card",
            parentID: "om_forwarded_fugue_card",
            chatID: "oc_group_alpha",
            chatType: "group",
            senderOpenID: "ou_owner_main",
            text: "帮我做 Code Review",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_fugue_bot", name: "Fugue")]
        )))

        XCTAssertEqual(mockMessaging.postedCards.count, 1)
        let relayCardObj = try XCTUnwrap(JSONSerialization.jsonObject(with: mockMessaging.postedCards[0].data) as? [String: Any])
        assertValidFeishuCard20Root(relayCardObj, cardName: "CrossGroupForwardedRelayCard", allowStandaloneButtons: true)
        let relayCardStr = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        XCTAssertTrue(relayCardStr.contains("relay_role"), "Quoting a forwarded live Fugue card must automatically open Agent Relay Launcher")
        XCTAssertTrue(relayCardStr.contains("Claude Code"))

        // 3. Live Topic Share (`📤 分享到群…` -> `open_share_picker` -> `share_topic_submit` with L1 group collaboration enabled)
        let rawDmBinding = try await coordinator.syncPaneInternal(pane: sourcePane, in: model, force: true, allowCreateTopic: true)
        let dmBinding = try XCTUnwrap(rawDmBinding)
        mockMessaging.postedCards.removeAll()
        mockMessaging.repliedCards.removeAll()

        let openPickerResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_open_share_picker",
            openMessageID: dmBinding.rootMessageID,
            openChatID: "oc_p2p_owner",
            operatorOpenID: "ou_owner_main",
            value: ["op": "open_share_picker", "block": dmBinding.blockID]
        )))
        XCTAssertEqual((openPickerResp?["toast"] as? [String: Any])?["type"] as? String, "info")
        let pickerReply = try XCTUnwrap(mockMessaging.repliedCards.last)
        let pickerObj = try XCTUnwrap(JSONSerialization.jsonObject(with: pickerReply.data) as? [String: Any])
        assertValidFeishuCard20Root(pickerObj, cardName: "ShareTopicPickerCard", allowStandaloneButtons: true)
        let pickerStr = String(decoding: pickerReply.data, as: UTF8.self)
        XCTAssertTrue(pickerStr.contains("客户端研发群"))
        XCTAssertTrue(pickerStr.contains("线上值班群"))

        let shareSubmitResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_submit_share_picker",
            openMessageID: pickerReply.id,
            openChatID: "oc_p2p_owner",
            operatorOpenID: "ou_owner_main",
            value: ["op": "share_topic_submit", "block": dmBinding.blockID],
            formValue: [
                "target_chat_id": "oc_group_alpha",
                "grant_group_talk": "1"
            ]
        )))
        XCTAssertEqual((shareSubmitResp?["toast"] as? [String: Any])?["type"] as? String, "success")

        let sharedGroupRoot = try XCTUnwrap(mockMessaging.postedCards.first { $0.receiveID == "oc_group_alpha" })
        XCTAssertEqual(sharedGroupRoot.receiveType, "chat_id")
        let migratedBinding = try XCTUnwrap(coordinator.boundTopics[sourcePane.id])
        XCTAssertEqual(migratedBinding.rootMessageID, sharedGroupRoot.id, "Bound topic root must migrate to the shared group")
        XCTAssertEqual(migratedBinding.chatID, "oc_group_alpha")

        // Because `grant_group_talk` was checked, a colleague in `oc_group_alpha` can immediately reply in the shared thread!
        let beforeDelivered = spawnedCommands.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_colleague_shared_reply",
            messageID: "om_colleague_shared_1",
            rootID: sharedGroupRoot.id,
            parentID: sharedGroupRoot.id,
            chatID: "oc_group_alpha",
            chatType: "group",
            senderOpenID: "ou_team_mate_9",
            text: "请顺便检查一下线程安全锁"
        )))
        XCTAssertEqual(spawnedCommands.count, beforeDelivered + 1)
        XCTAssertEqual(spawnedCommands.last, "请顺便检查一下线程安全锁")
    }

    func testInboundParserExtractsMergeForwardAndInteractiveCardSnapshots() throws {
        let embeddedUUID = UUID()
        let cardContentObj: [String: Any] = [
            "schema": "2.0",
            "body": [
                "elements": [
                    [
                        "tag": "markdown",
                        "content": "**Claude Code · Fugue**  <text_tag color='green'>空闲</text_tag>\n📂 ~/repos/Fugue"
                    ],
                    [
                        "tag": "button",
                        "text": ["tag": "plain_text", "content": "🖥 网页终端"],
                        "behaviors": [
                            [
                                "type": "callback",
                                "value": [
                                    "op": "open_web_terminal",
                                    "block": "block:\(embeddedUUID.uuidString.lowercased())"
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let cardContentStr = String(decoding: try JSONSerialization.data(withJSONObject: cardContentObj), as: UTF8.self)

        let items: [[String: Any]] = [
            [
                "message_id": "om_merge_root",
                "msg_type": "merge_forward",
                "body": ["content": "合并转发消息"]
            ],
            [
                "message_id": "om_child_1",
                "msg_type": "text",
                "body": ["content": #"{"text":"线上出现 OOM 告警"}"#]
            ],
            [
                "message_id": "om_child_2",
                "msg_type": "interactive",
                "body": ["content": cardContentStr]
            ]
        ]

        let snapshot = try XCTUnwrap(FeishuInboundParser.extractSnapshotFromMessageItems(items, rootMessageID: "om_merge_root"))
        XCTAssertEqual(snapshot.msgType, "merge_forward")
        XCTAssertEqual(snapshot.embeddedPaneID, embeddedUUID)
        XCTAssertTrue(snapshot.extractedText.contains("线上出现 OOM 告警"))
        XCTAssertTrue(snapshot.extractedText.contains("Claude Code · Fugue"))
        XCTAssertFalse(snapshot.extractedText.contains("合并转发消息"), "Outer merge_forward placeholder shell must be stripped")
    }

    @MainActor
    func testBotmuxStyleCompactMentionFooterTargetsSpecificRecipientAndStripsOnForward() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        // 1. Card JSON 2.0 schema & Botmux-style compact `发送给：@xxx` footer directly attached to TerminalSegmentCard
        let segObj = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: "All tests passed.",
            mentionOpenID: "ou_target_person"
        )
        assertValidFeishuCard20Root(segObj, cardName: "TerminalSegmentCardWithMention")

        let body = try XCTUnwrap(segObj["body"] as? [String: Any])
        XCTAssertEqual(body["padding"] as? String, "0px 0px 8px 0px")
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        let footerEl = try XCTUnwrap(elements.last)
        XCTAssertEqual(footerEl["tag"] as? String, "markdown")
        XCTAssertEqual(footerEl["element_id"] as? String, FeishuStreamingCardBuilder.mentionFooterElementID)
        XCTAssertEqual(footerEl["text_size"] as? String, "notation", "Must use Feishu's smallest notation caption size")
        let footerContent = try XCTUnwrap(footerEl["content"] as? String)
        XCTAssertEqual(footerContent, "<font color='grey'>发送给：<at id=ou_target_person></at></font>")
        XCTAssertFalse(footerContent.contains("回复完成"))
        XCTAssertFalse(footerContent.contains("✅"))

        // Invalid / non-open_id values must omit the mention footer cleanly
        let noMentionObj = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: "Output",
            mentionOpenID: "oc_group_not_a_user"
        )
        let noMentionElements = try XCTUnwrap((noMentionObj["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        XCTAssertFalse(noMentionElements.contains { ($0["element_id"] as? String) == FeishuStreamingCardBuilder.mentionFooterElementID })

        let segData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
            agentName: "Claude Code",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .done,
            terminalText: "All tests passed.",
            mentionOpenID: "ou_target_person"
        )
        let rawSegJSON = String(decoding: segData, as: UTF8.self)
        XCTAssertTrue(rawSegJSON.contains("<at id=ou_target_person></at>"), "Closing </at> must not escape slashes")

        // Quoted/forwarded card parser must strip the mention footer so `<at id=...>` never leaks into prompt context
        let forwardedItems: [[String: Any]] = [
            [
                "message_id": "om_forwarded_card",
                "msg_type": "interactive",
                "body": ["content": rawSegJSON]
            ]
        ]
        let forwardedSnap = try XCTUnwrap(FeishuInboundParser.extractSnapshotFromMessageItems(forwardedItems, rootMessageID: "om_forwarded_card"))
        XCTAssertTrue(forwardedSnap.extractedText.contains("All tests passed."))
        XCTAssertFalse(forwardedSnap.extractedText.contains("ou_target_person"))
        XCTAssertFalse(forwardedSnap.extractedText.contains("<at"))

        // 2. End-to-end Coordinator routing:
        //    - Silent during streaming (`.working`), NO `<at>` on initial/streaming cards
        //    - On turn completion, withdraws temporary streaming card (`deleteMessage`) and POSTs the completed
        //      `TerminalSegmentCard` with `发送给：@xxx` attached right at the bottom of THAT card (Botmux style, 1 card total!)
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: "协作群",
            chatMode: "group",
            botOpenID: "ou_fugue_bot"
        )
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent()
        ))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        var terminalOutput = "Claude ready\n"
        coordinator.terminalCaptureProvider = { _ in terminalOutput }

        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_mention_1",
            appSecret: "sec_mention_1",
            targetID: "oc_collab_grp",
            receiveIDType: .chatID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_main"
        ))

        let rawBinding = try await coordinator.syncPaneInternal(
            pane: pane,
            in: model,
            force: true,
            allowCreateTopic: true
        )
        let binding = try XCTUnwrap(rawBinding)
        let rootStr = String(decoding: try XCTUnwrap(mockMessaging.postedCards.last?.data), as: UTF8.self)
        let initSegStr = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(rootStr.contains("<at id="), "Session TopicRootCard itself must not carry @mention")
        XCTAssertFalse(initSegStr.contains("<at id="), "Initial bound segment card must NOT prematurely @-ping")

        // Grant L1 collaborator Alice (`ou_alice_collab`)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_grant_alice_m",
            messageID: "om_grant_alice_m",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_collab_grp",
            chatType: "group",
            senderOpenID: "ou_owner_main",
            text: "/grant @_user_1 5 1h",
            mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_alice_collab", name: "Alice")]
        )))

        // Alice sends a prompt -> initial streaming Segment #1 (.working) MUST NOT @ Alice yet!
        mockMessaging.repliedCards.removeAll()
        mockMessaging.patchedCards.removeAll()
        mockMessaging.deletedMessageIDs.removeAll()
        pane.statuses["agent"] = ProgramStatus(
            id: "agent",
            state: 1, // .working
            kind: 0,
            progress: -1,
            app: "claude",
            message: "",
            title: "Claude Code",
            since: Date()
        )
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_alice_turn_m",
            messageID: "om_alice_turn_m",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_collab_grp",
            chatType: "group",
            senderOpenID: "ou_alice_collab",
            text: "帮我看一下这里的崩溃日志"
        )))

        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let aliceStreamingCardID = mockMessaging.repliedCards[0].id
        let aliceTurnSegStr = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        XCTAssertFalse(aliceTurnSegStr.contains("<at id="), "Initial turn segment card during .working must stay silent without @mention")

        // Mid-turn streaming output while still `.working` -> patches Segment #1 WITHOUT @mention and deletes/posts NOTHING!
        mockMessaging.patchedCards.removeAll()
        terminalOutput += "Analyzing crash trace...\nInspecting stack frames...\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "Must keep the single streaming card while .working")
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty)
        let aliceMidStreamPatch = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(aliceMidStreamPatch.contains("<at id="), "Mid-stream card patches must stay free of @mention")

        // Alice's turn finishes (`.done`) -> patches `aliceStreamingCardID` IN PLACE
        // with `发送给：<at id=ou_alice_collab></at>` attached right at the bottom (NO recall, NO extra card)!
        mockMessaging.patchedCards.removeAll()
        terminalOutput += "Fixed nil unwrap in handler.\n"
        pane.statuses["agent"] = ProgramStatus(
            id: "agent",
            state: 2, // .done
            kind: 0,
            progress: -1,
            app: "claude",
            message: "",
            title: "Claude Code",
            since: Date()
        )
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Must never withdraw streaming card on completion")
        XCTAssertEqual(mockMessaging.repliedCards.map(\.id), [aliceStreamingCardID], "Must not post a new reply card on completion")
        let aliceCompletedPatch = try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == aliceStreamingCardID }))
        let aliceCompletedCardStr = String(decoding: aliceCompletedPatch.data, as: UTF8.self)
        XCTAssertTrue(aliceCompletedCardStr.contains("Fixed nil unwrap in handler."), "Completed card must contain the turn reply body")
        XCTAssertTrue(aliceCompletedCardStr.contains("发送给：<at id=ou_alice_collab></at>"), "Completed card footer must @ Alice specifically")
        XCTAssertFalse(aliceCompletedCardStr.contains("<at id=ou_owner_main></at>"))
        XCTAssertFalse(aliceCompletedCardStr.contains("回复完成"))
        XCTAssertFalse(aliceCompletedCardStr.contains("✅"))

        // Subsequent sync ticks while idle/done must NOT re-delete/re-post, re-patch, or strip Alice's footer!
        let aliceFinalCardID = aliceStreamingCardID
        mockMessaging.deletedMessageIDs.removeAll()
        mockMessaging.patchedCards.removeAll()
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Completion patch must fire only once per turn")
        XCTAssertTrue(mockMessaging.patchedCards.isEmpty, "Idle repeat sync must not re-patch completed card")
        XCTAssertEqual(mockMessaging.repliedCards.map(\.id), [aliceFinalCardID])

        // Next, Owner sends a prompt on a non-OSC CLI (`pane.statuses` cleared):
        // Sealing Alice's completed card preserves Alice's `发送给：@Alice` footer, while Owner's new streaming card starts silent!
        pane.statuses.removeAll()
        mockMessaging.repliedCards.removeAll()
        mockMessaging.patchedCards.removeAll()
        mockMessaging.deletedMessageIDs.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_turn_m",
            messageID: "om_owner_turn_m",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_collab_grp",
            chatType: "group",
            senderOpenID: "ou_owner_main",
            text: "很好，继续补一下单测"
        )))
        let sealedAlicePatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == aliceFinalCardID })
        let sealedAliceStr = String(decoding: sealedAlicePatch.data, as: UTF8.self)
        let ownerStreamingCardID = try XCTUnwrap(mockMessaging.repliedCards.last?.id)
        let ownerTurnSegStr = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(sealedAliceStr.contains("发送给：<at id=ou_alice_collab></at>"), "Sealing Alice's completed card must preserve Alice's footer")
        XCTAssertFalse(ownerTurnSegStr.contains("<at id="), "Owner's new streaming segment must omit @mention during .working")

        // Non-OSC CLI emits chunk 1 -> kept in `.working` during settle window, still silent without @mention
        terminalOutput += "\nRunning FeishuBridgeTests...\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Non-OSC streaming chunk within settle window must not prematurely @-notify")

        // Settle window elapses -> patches `ownerStreamingCardID` IN PLACE with `发送给：@Owner` (no recall, no new reply card)!
        coordinator.idleCompletionSettleInterval = 0
        terminalOutput += "Executed 29 tests, with 0 failures.\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty)
        XCTAssertEqual(mockMessaging.repliedCards.map(\.id), [ownerStreamingCardID], "Must keep only Owner's single card without posting a new message")
        let ownerCompletedPatch = try XCTUnwrap(mockMessaging.patchedCards.last(where: { $0.messageID == ownerStreamingCardID }))
        let ownerCompletedStr = String(decoding: ownerCompletedPatch.data, as: UTF8.self)
        XCTAssertTrue(ownerCompletedStr.contains("Executed 29 tests, with 0 failures."))
        XCTAssertTrue(ownerCompletedStr.contains("发送给：<at id=ou_owner_main></at>"), "Owner's turn completion must attach 发送给：@Owner at bottom")
        XCTAssertFalse(ownerCompletedStr.contains("<at id=ou_alice_collab></at>"))
    }

    @MainActor
    func testSharedGroupTopicPostMentionStrippingDualRootRoutingAndReadOnlyNotice() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        XCTAssertTrue(FeishuSetupPlan.requiredScopes.contains("im:message.group_msg"))

        // 1. Desktop Feishu rich-text (`post`) thread reply with `@Fugue` must strip `@_user_1` cleanly without leaking `@Fugue` into prompt text.
        let postContentString = #"{"title":"","content":[[{"tag":"at","user_id":"@_user_1","user_name":"Fugue"},{"tag":"text","text":" 检查当前分支状态"}]]}"#
        let postPayloadObj: [String: Any] = [
            "header": [
                "event_type": "im.message.receive_v1",
                "event_id": "evt_post_group_reply_1"
            ],
            "event": [
                "sender": [
                    "sender_type": "user",
                    "sender_id": ["open_id": "ou_owner_share"]
                ],
                "message": [
                    "message_id": "om_post_reply_1",
                    "root_id": "om_root_2",
                    "parent_id": "om_root_2",
                    "chat_id": "oc_shared_grp",
                    "chat_type": "group",
                    "message_type": "post",
                    "content": postContentString,
                    "mentions": [
                        [
                            "key": "@_user_1",
                            "id": ["open_id": "ou_bot_fugue"],
                            "name": "Fugue"
                        ]
                    ]
                ]
            ]
        ]
        let postPayloadData = try JSONSerialization.data(withJSONObject: postPayloadObj)
        guard case .message(let parsedPostMsg) = try XCTUnwrap(FeishuInboundParser.parse(payload: postPayloadData)) else {
            XCTFail("Expected inbound post message")
            return
        }
        XCTAssertEqual(parsedPostMsg.text, "检查当前分支状态")

        // 2. Start topic in DM (`om_root_1`), then share to Group (`om_root_2`) where `im:message.group_msg` is NOT enabled (`false`).
        let mockMessaging = MockFeishuMessaging()
        mockMessaging.groupAllMessageScopeToReturn = false
        mockMessaging.identityToReturn = FeishuBotIdentity(botName: "Fugue", botOpenID: "ou_bot_fugue")
        mockMessaging.discoveredChatsToReturn = [FeishuDiscoveredChat(id: "oc_shared_grp", name: "研发联调群")]

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent("agy"),
            label: "Antigravity"
        ))
        pane.title = "Antigravity"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in "Antigravity CLI 1.5.6\nReady." }
        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, submit in
            if submit { deliveredPrompts.append(text) }
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_share_fix",
            appSecret: "sec_share_fix",
            targetID: "ou_owner_share",
            receiveIDType: .openID
        ))
        try? await Task.sleep(nanoseconds: 80_000_000)

        let rawDMBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let dmBinding = try XCTUnwrap(rawDMBinding)
        XCTAssertEqual(dmBinding.rootMessageID, "om_root_1")
        let dmRootStr = String(decoding: try XCTUnwrap(mockMessaging.postedCards.first?.data), as: UTF8.self)
        XCTAssertTrue(dmRootStr.contains("点进此话题直接回复消息"), "DM TopicRootCard does not require @bot")
        XCTAssertFalse(dmRootStr.contains("群话题下请"))

        // Share topic to `oc_shared_grp` without granting L1 group talk
        let shareResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_share_submit_grp",
            openMessageID: "om_picker_1",
            openChatID: "oc_p2p_dm",
            operatorOpenID: "ou_owner_share",
            value: ["op": "share_topic_submit", "block": dmBinding.blockID],
            formValue: ["target_chat_id": "oc_shared_grp", "grant_group_talk": "0"]
        )))
        let shareToast = shareResp?["toast"] as? [String: Any]
        XCTAssertEqual(shareToast?["type"] as? String, "success")
        let sharedGroupRootCard = try XCTUnwrap(mockMessaging.postedCards.last { $0.receiveID == "oc_shared_grp" })
        XCTAssertEqual(sharedGroupRootCard.id, "om_root_2")
        let sharedGroupRootStr = String(decoding: sharedGroupRootCard.data, as: UTF8.self)
        XCTAssertTrue(sharedGroupRootStr.contains("群话题下请 @Fugue 回复"), "Group TopicRootCard must explicitly remind users to @Fugue when im:message.group_msg is missing")

        // 3. Replying `@Fugue` inside shared Group (`om_root_2`) delivers clean prompt and replies inside `om_root_2`
        mockMessaging.repliedCards.removeAll()
        _ = await coordinator.handleInboundEvent(.message(parsedPostMsg))
        XCTAssertEqual(deliveredPrompts, ["检查当前分支状态"])
        XCTAssertEqual(mockMessaging.repliedCards.last?.rootID, "om_root_2")

        // 4. Replying back in original DM thread (`om_root_1`) switches active reply root back to `om_root_1` so DM thread gets its reply card!
        mockMessaging.repliedCards.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_back_in_dm_1",
            messageID: "om_back_dm_1",
            rootID: "om_root_1",
            parentID: "om_root_1",
            chatID: "oc_p2p_dm",
            chatType: "p2p",
            senderOpenID: "ou_owner_share",
            text: "回到私聊继续问一句"
        )))
        XCTAssertEqual(deliveredPrompts, ["检查当前分支状态", "回到私聊继续问一句"])
        XCTAssertEqual(mockMessaging.repliedCards.last?.rootID, "om_root_1", "Replying in original DM thread must post the turn reply card in om_root_1")

        // 5. Ungranted L0 Guest `@Fugue` in `om_root_2` receives a 1-time read-only notice (deduplicated) and injects zero prompts!
        mockMessaging.repliedCards.removeAll()
        for attempt in 1...2 {
            _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt_guest_at_\(attempt)",
                messageID: "om_guest_at_\(attempt)",
                rootID: "om_root_2",
                parentID: "om_root_2",
                chatID: "oc_shared_grp",
                chatType: "group",
                senderOpenID: "ou_ungranted_guest",
                text: "帮我也跑一下",
                mentions: [FeishuMessageMention(key: "@_user_1", openID: "ou_bot_fugue", name: "Fugue")]
            )))
        }
        XCTAssertEqual(deliveredPrompts.count, 2, "L0 Guest must never inject prompts")
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "Read-only notice must be deduplicated per user/thread")
        let guestNoticeStr = String(decoding: mockMessaging.repliedCards[0].data, as: UTF8.self)
        XCTAssertTrue(guestNoticeStr.contains("只读分享话题"))
        XCTAssertTrue(guestNoticeStr.contains("<at id=ou_ungranted_guest></at>"))
    }

    @MainActor
    func testExitedSessionFinalizesRootAndSegmentCardsAndIgnoresCodexBrailleBanner() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        // 1. OpenAI Codex Braille ASCII art logo must NOT false-positively trigger `isLikelyWorking` (`运行中`)
        let codexSplashLines = [
            "  >_ OpenAI Codex (v0.167.2)",
            "     ~/repos",
            "  permissions: YOLO mode",
            "                                                             ⠙⠛⠛⠛⠻⠛⢿⣿⣿⣿⣿⣷⣾⣿⣿⣿⡿⠏",
            "                                                                    ⠈⠙⠛⠿⠿⠿⠿⠛⠉"
        ]
        XCTAssertFalse(
            FeishuViewportExtractor.detectLikelyWorking(in: codexSplashLines),
            "Contiguous Braille ASCII art logo must not be mistaken for a CLI spinner"
        )
        XCTAssertTrue(
            FeishuViewportExtractor.detectLikelyWorking(in: ["  ⠙ Analyzing workspace..."]),
            "Standalone CLI Braille spinner must still be detected as working"
        )

        // 2. TopicRootCard updates from `运行中` -> `空闲` on state transition, and both TopicRootCard + SegmentCard
        //    update to `已退出` (`Exited`) when the session exits (pane closed / process exited / persisted stale binding).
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

        var screenText = "⠙ Running initial analysis..."
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_exit_1",
            appSecret: "sec_exit_1",
            targetID: "ou_owner_exit",
            receiveIDType: .openID
        ))

        let rawInitial = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let initial = try XCTUnwrap(rawInitial)
        XCTAssertEqual(initial.activityState, .working)
        let postedRootStr = String(decoding: try XCTUnwrap(mockMessaging.postedCards.first?.data), as: UTF8.self)
        XCTAssertTrue(postedRootStr.contains("运行中"))

        // Transition `working` -> `idle`: TopicRootCard (`om_root_1`) MUST also be patched from `运行中` to `空闲`!
        mockMessaging.patchedCards.removeAll()
        screenText = "✓ Initial analysis complete.\nDone! Ready for next prompt."
        let rawIdleUpdated = try await coordinator.syncPaneInternal(pane: pane, in: model, force: false, allowCreateTopic: false)
        let idleUpdated = try XCTUnwrap(rawIdleUpdated)
        XCTAssertEqual(idleUpdated.activityState, .idle)
        let rootIdlePatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == initial.rootMessageID })
        let rootIdleStr = String(decoding: rootIdlePatch.data, as: UTF8.self)
        XCTAssertTrue(rootIdleStr.contains("空闲"), "TopicRootCard must transition from 运行中 to 空闲 when turn completes")
        XCTAssertFalse(rootIdleStr.contains("运行中"))

        // Transition back to `working`, then close the session/pane (even when it is the ONLY tab so live panes become empty!)
        screenText += "\n⠋ Executing long task..."
        let rawWorkingAgain = try await coordinator.syncPaneInternal(pane: pane, in: model, force: false, allowCreateTopic: false)
        let workingAgain = try XCTUnwrap(rawWorkingAgain)
        XCTAssertEqual(workingAgain.activityState, .working)

        mockMessaging.patchedCards.removeAll()
        pane.exited = 0
        await coordinator.tickStreamingLoop()

        XCTAssertNil(coordinator.boundTopics[pane.id], "Exited pane must be unbound after finalizing cards")
        let rootExitPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == initial.rootMessageID })
        let rootExitStr = String(decoding: rootExitPatch.data, as: UTF8.self)
        XCTAssertTrue(rootExitStr.contains("已退出"), "Exited TopicRootCard must show 已退出 instead of 运行中")
        XCTAssertTrue(rootExitStr.contains("该 Agent 会话已退出"))
        XCTAssertFalse(rootExitStr.contains("网页终端"), "Exited TopicRootCard should omit live action buttons")

        let segExitPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == workingAgain.streamingMessageID })
        let segExitStr = String(decoding: segExitPatch.data, as: UTF8.self)
        XCTAssertTrue(segExitStr.contains("已退出"), "Exited TerminalSegmentCard must show 已退出 instead of 运行中")
        XCTAssertTrue(segExitStr.contains("Done! Ready for next prompt."), "Exited TerminalSegmentCard must preserve terminal output")
        XCTAssertFalse(segExitStr.contains("Executing long task"), "Transient spinner thinking line must remain hidden")

        // 3. Stale persisted `working` binding from a previous app launch is finalized to `已退出` on startup tick while keeping its terminal text!
        let stalePaneID = UUID()
        let staleBinding = FeishuTopicBinding(
            paneID: stalePaneID,
            blockID: "block:" + stalePaneID.uuidString.lowercased(),
            rootMessageID: "om_stale_root",
            streamingMessageID: "om_stale_seg",
            workspaceName: "humming-steppe",
            tabTitle: "Codex",
            agentName: "Codex",
            displayPath: "~/repos",
            activityState: .working,
            lastSignature: "Codex\u{1F}Codex\u{1F}~/repos\u{1F}working\u{1F}1\u{1F}0\u{1F}\u{1F}ou_owner_exit\u{1F}>_ OpenAI Codex\nSession output preserved",
            lastUpdatedAt: Date(),
            chatType: "p2p",
            notifyOpenID: "ou_owner_exit"
        )
        let encodedStale = try JSONEncoder().encode([stalePaneID: staleBinding])
        defaults.set(encodedStale, forKey: "feishuBridgeTopicBindings")

        mockMessaging.patchedCards.removeAll()
        let restartedCoordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { restartedCoordinator.stop() }
        await restartedCoordinator.tickStreamingLoop()

        XCTAssertNil(restartedCoordinator.boundTopics[stalePaneID])
        let staleRootPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_stale_root" })
        XCTAssertTrue(String(decoding: staleRootPatch.data, as: UTF8.self).contains("已退出"))
        let staleSegPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == "om_stale_seg" })
        let staleSegStr = String(decoding: staleSegPatch.data, as: UTF8.self)
        XCTAssertTrue(staleSegStr.contains("已退出"))
        XCTAssertTrue(staleSegStr.contains("Session output preserved"))
    }

    @MainActor
    func testMultiStepSpinnerFlickerAndPostCompletionOutputNeverRepeatedlyWithdrawCards() async throws {
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)

        // 1. Claude Code TUI spinner detection vs completed summary & static bullets, and rawActivityLines preservation.
        XCTAssertTrue(FeishuViewportExtractor.detectLikelyWorking(in: ["✻ Thinking…"]))
        XCTAssertTrue(FeishuViewportExtractor.detectLikelyWorking(in: ["  ✳ Reading file..."]))
        XCTAssertFalse(FeishuViewportExtractor.detectLikelyWorking(in: ["✻ Baked for 42s"]))
        XCTAssertFalse(FeishuViewportExtractor.detectLikelyWorking(in: ["⏺ Done reading files..."]))

        let rawCapture = """
        Here is some output
        ────────────────────────
        > 
        ────────────────────────
          ? for shortcuts · esc to interrupt
        """
        let cleanLines = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: rawCapture)
        let rawLines = FeishuTerminalOutputSegmenter.rawActivityLines(from: rawCapture)
        XCTAssertFalse(cleanLines.contains(where: { $0.contains("esc to interrupt") }))
        XCTAssertTrue(rawLines.contains(where: { $0.contains("esc to interrupt") }))

        // 2. Non-OSC multi-step turn: spinner flicker + Track A `.streaming` + settle window must NOT
        //    prematurely withdraw, must swap ONCE at completion, and must NEVER re-arm on post-completion output.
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

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 1.5

        var screenText = "Claude ready\n"
        var mockTranscript = FeishuTrackATranscript(
            userPrompt: nil,
            assistantMarkdown: nil,
            thinkingPreview: nil,
            recentTools: [],
            narrationSteps: [],
            totalToolCount: 0,
            turnState: .streaming
        )
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (transcript: mockTranscript, modifiedAt: Date())
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_oneshot_1",
            appSecret: "sec_oneshot_1",
            targetID: "ou_owner_oneshot",
            receiveIDType: .openID,
            allowInboundControl: true,
            ownerOpenID: "ou_owner_oneshot"
        ))

        let rawBinding = try await coordinator.syncPaneInternal(
            pane: pane,
            in: model,
            force: true,
            allowCreateTopic: true
        )
        let binding = try XCTUnwrap(rawBinding)

        // Send an inbound Feishu prompt to start 1 turn.
        mockMessaging.repliedCards.removeAll()
        mockMessaging.patchedCards.removeAll()
        mockMessaging.deletedMessageIDs.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_oneshot_turn",
            messageID: "om_oneshot_turn",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_oneshot",
            chatType: "p2p",
            senderOpenID: "ou_owner_oneshot",
            text: "排查这个问题"
        )))
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        // The prompt is acknowledged with a `Typing` reaction right away, before any agent output exists.
        for _ in 0..<50 where mockMessaging.addedReactions.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mockMessaging.addedReactions.first?.messageID, "om_oneshot_turn")
        XCTAssertEqual(mockMessaging.addedReactions.first?.emojiType, "Typing")
        XCTAssertTrue(mockMessaging.removedReactions.isEmpty, "The reaction stays while the turn runs")

        // Step 1: spinner active
        screenText += "✻ Thinking…\nReading files...\n"
        let rawStep1 = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let step1 = try XCTUnwrap(rawStep1)
        XCTAssertEqual(step1.activityState, .working)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty)

        // Step 2: spinner disappears between tool calls while Track A is `.streaming` and within settle window
        screenText = "Claude ready\nRead 3 files.\n"
        let rawStep2 = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let step2 = try XCTUnwrap(rawStep2)
        XCTAssertEqual(step2.activityState, .working)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Mid-turn tool pause must NOT withdraw streaming card")

        // Step 3: turn completes via Track A `.completed` + settled output
        mockTranscript.turnState = .completed
        coordinator.idleCompletionSettleInterval = 0
        screenText = "Claude ready\nRead 3 files.\nRoot cause found and fixed.\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let rawStep3 = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let step3 = try XCTUnwrap(rawStep3)
        XCTAssertEqual(step3.activityState, .idle)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Must patch existing card in place without recalling")
        XCTAssertEqual(mockMessaging.repliedCards.count, 1, "Must keep the single turn reply card without posting a new message")
        let finalPatched = try XCTUnwrap(mockMessaging.patchedCards.last)
        let finalStr = String(decoding: finalPatched.data, as: UTF8.self)
        XCTAssertTrue(finalStr.contains("发送给：<at id=ou_owner_oneshot></at>"))
        for _ in 0..<50 where mockMessaging.removedReactions.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(mockMessaging.removedReactions.first?.messageID, "om_oneshot_turn", "Turn completion removes the Typing reaction")
        XCTAssertEqual(mockMessaging.removedReactions.first?.reactionID, mockMessaging.addedReactions.first?.reactionID)

        // Step 4: Post-completion terminal activity/output WITHOUT a new Feishu prompt must NEVER re-arm or withdraw again!
        let finalCardID = mockMessaging.repliedCards[0].id
        mockMessaging.deletedMessageIDs.removeAll()
        screenText += "\n✻ Background refresh…\nAdditional trailing log line.\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        screenText = "Claude ready\nRead 3 files.\nRoot cause found and fixed.\nAdditional trailing log line.\n"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Post-completion output must NEVER trigger another withdraw/repost cycle")
        XCTAssertEqual(mockMessaging.repliedCards.map(\.id), [finalCardID])
    }

    @MainActor
    func testLauncherModelDiscoveryNeverCachesFallbackRefreshesOnBinaryUpdateAndPatchesSlowDiscovery() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        _ = try XCTUnwrap(model.newTab(cwd: "/tmp", command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])))

        final class DiscoveryState: @unchecked Sendable {
            private let lock = NSLock()
            var agyCalls = 0
            var claudeCalls = 0
            var agyFingerprint = "agy-v1"
            var agyDelayNs: UInt64 = 0
            var claudeDelayNs: UInt64 = 0
        }
        let state = DiscoveryState()

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.launcherCatalogInlineTimeoutNs = 60_000_000 // 60ms
        coordinator.launcherDeferredPatchSettleDelayNs = 20_000_000 // 20ms
        coordinator.executableFingerprintProvider = { agent in
            agent == .antigravity ? state.agyFingerprint : "fp-\(agent.rawValue)"
        }
        coordinator.asyncModelCatalogDiscoverer = { agent in
            switch agent {
            case .antigravity:
                let (callIndex, delayNs, fp): (Int, UInt64, String) = {
                    state.agyCalls += 1
                    return (state.agyCalls, state.agyDelayNs, state.agyFingerprint)
                }()
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                if callIndex == 1 {
                    return FeishuAgentModelDiscoveryResult(
                        options: FeishuAgentModelCatalog.staticFallback(for: .antigravity),
                        isLive: false,
                        executableFingerprint: fp
                    )
                }
                if fp == "agy-v1" {
                    return FeishuAgentModelDiscoveryResult(
                        options: [
                            FeishuAgentModelOption(
                                id: "gemini-live-v1",
                                label: "Gemini Live V1",
                                efforts: ["low", "high"]
                            )
                        ],
                        isLive: true,
                        executableFingerprint: fp
                    )
                }
                return FeishuAgentModelDiscoveryResult(
                    options: [
                        FeishuAgentModelOption(
                            id: "gemini-live-v2",
                            label: "Gemini Live V2",
                            efforts: ["low", "high", "max"]
                        )
                    ],
                    isLive: true,
                    executableFingerprint: fp
                )
            case .claude:
                state.claudeCalls += 1
                let delayNs = state.claudeDelayNs
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                return FeishuAgentModelDiscoveryResult(
                    options: [
                        FeishuAgentModelOption(
                            id: "claude-fable-live",
                            label: "Fable Live",
                            efforts: ["low", "medium", "high", "max"],
                            isDefault: true,
                            supportsFastMode: true
                        )
                    ],
                    isLive: true,
                    executableFingerprint: "fp-claude"
                )
            default:
                return FeishuAgentModelDiscoveryResult(
                    options: FeishuAgentModelCatalog.staticFallback(for: agent),
                    isLive: true,
                    executableFingerprint: "fp-\(agent.rawValue)"
                )
            }
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_live_discovery",
            appSecret: "sec_live_discovery",
            targetID: "ou_owner_live",
            receiveIDType: .openID,
            domain: .feishu,
            autoBindAgentPanes: false,
            ownerOpenID: "ou_owner_live",
            defaultLauncherAgent: FeishuLauncherAgent.antigravity.rawValue
        ))

        // 1. First launcher open fails discovery (`isLive: false`) -> returns fallback AND must NOT poison cache
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_disc_1",
            messageID: "om_disc_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_disc",
            chatType: "p2p",
            senderOpenID: "ou_owner_live",
            text: "new"
        )))
        let card1Raw = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        XCTAssertTrue(card1Raw.contains("gemini-4-carbon"))
        XCTAssertFalse(card1Raw.contains("gemini-live-v1"))

        // 2. Slow live retry on next launcher open (`agyDelayNs = 160ms > 60ms` inline budget):
        //    proves fallback wasn't cached (`agyCalls == 2`), returns fallback immediately on post,
        //    and asynchronously PATCHes `launcherID2` once slow RPC finishes!
        state.agyDelayNs = 160_000_000
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_disc_2",
            messageID: "om_disc_2",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_disc",
            chatType: "p2p",
            senderOpenID: "ou_owner_live",
            text: "new"
        )))
        let launcherID2 = mockMessaging.postedCards[1].id
        let card2Initial = String(decoding: mockMessaging.postedCards[1].data, as: UTF8.self)
        XCTAssertTrue(card2Initial.contains("gemini-4-carbon"))
        XCTAssertFalse(card2Initial.contains("gemini-live-v1"))

        for _ in 0..<40 {
            if mockMessaging.patchedCards.contains(where: {
                $0.messageID == launcherID2 && String(decoding: $0.data, as: UTF8.self).contains("gemini-live-v1")
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(
            mockMessaging.patchedCards.contains {
                $0.messageID == launcherID2 && String(decoding: $0.data, as: UTF8.self).contains("gemini-live-v1")
            },
            "Slow cold discovery for postLauncherDraftCard must PATCH the active launcher card once live models arrive"
        )
        XCTAssertEqual(state.agyCalls, 2)

        // 3. Binary upgrade (`agyFingerprint = "agy-v2"`) invalidates cache and fetches fresh v2 models
        state.agyDelayNs = 0
        state.agyFingerprint = "agy-v2"
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_disc_3",
            messageID: "om_disc_3",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_disc",
            chatType: "p2p",
            senderOpenID: "ou_owner_live",
            text: "new"
        )))
        let card3Raw = String(decoding: mockMessaging.postedCards[2].data, as: UTF8.self)
        XCTAssertTrue(card3Raw.contains("gemini-live-v2"), "Changing executable fingerprint must invalidate cache and fetch updated models")
        let launcherID3 = mockMessaging.postedCards[2].id

        // 4. Slow discovery on `handleLauncherAgentChange` -> `.claude` returns static fallback inline,
        //    then waits settle delay and PATCHes the card with `claude-fable-live`
        state.claudeDelayNs = 160_000_000
        mockMessaging.patchedCards.removeAll()
        let switchResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_disc_switch_claude",
            openMessageID: launcherID3,
            openChatID: "oc_dm_disc",
            operatorOpenID: "ou_owner_live",
            value: ["op": "launcher_select_agent", "option": "claude"]
        )))
        let inlineCard = try XCTUnwrap((switchResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        let inlineRaw = String(decoding: try JSONSerialization.data(withJSONObject: inlineCard), as: UTF8.self)
        XCTAssertTrue(inlineRaw.contains("claude-opus-5-5"))
        XCTAssertFalse(inlineRaw.contains("claude-fable-live"))

        for _ in 0..<40 {
            if mockMessaging.patchedCards.contains(where: {
                $0.messageID == launcherID3 && String(decoding: $0.data, as: UTF8.self).contains("claude-fable-live")
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(
            mockMessaging.patchedCards.contains {
                $0.messageID == launcherID3 && String(decoding: $0.data, as: UTF8.self).contains("claude-fable-live")
            },
            "Slow discovery after switching agent must PATCH the launcher card with live Claude models"
        )

        // 5. Persisted live catalogs survive coordinator/app restart when executable fingerprint matches
        let coordinator2 = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator2.modelCatalogDiscoverer = nil
        coordinator2.executableFingerprintProvider = { agent in
            agent == .antigravity ? "agy-v2" : "fp-\(agent.rawValue)"
        }
        coordinator2.asyncModelCatalogDiscoverer = { agent in
            XCTFail("Persisted live catalog for \(agent.rawValue) should satisfy restart without re-probing")
            return FeishuAgentModelDiscoveryResult(
                options: FeishuAgentModelCatalog.staticFallback(for: agent),
                isLive: false,
                executableFingerprint: nil
            )
        }
        _ = await coordinator2.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_disc_restart",
            messageID: "om_disc_restart",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_disc",
            chatType: "p2p",
            senderOpenID: "ou_owner_live",
            text: "new"
        )))
        let restartedCardRaw = String(decoding: mockMessaging.postedCards[3].data, as: UTF8.self)
        XCTAssertTrue(restartedCardRaw.contains("gemini-live-v2"), "Persisted live catalog must populate card immediately across restarts")
    }

    @MainActor
    func testMultiWindowSessionDisambiguationAndNewWindowLauncher() async throws {
        let suiteName = TestDefaults.name("feishu-multi-window-\(UUID().uuidString)")
        let defaults = try XCTUnwrap(TestDefaults.suite(suiteName))
        defer { defaults.removeTestSuite(named: suiteName) }
        defaults.set(AppLanguage.simplifiedChinese.rawValue, forKey: AppLanguage.defaultsKey)
        Localization.shared.set(.simplifiedChinese)
        defer { Localization.shared.set(.system) }

        let tempDir1 = FileManager.default.temporaryDirectory.appendingPathComponent("feishu-mw-1-\(UUID().uuidString)")
        let tempDir2 = FileManager.default.temporaryDirectory.appendingPathComponent("feishu-mw-2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir1)
            try? FileManager.default.removeItem(at: tempDir2)
        }

        let mockMessaging = MockFeishuMessaging()
        let store1 = WorkspaceSessionStore()
        let store2 = WorkspaceSessionStore()
        let model1 = WorkspaceModel(cwd: tempDir1.path, defaults: defaults, startShell: false, sessionStore: store1)
        _ = try model1.setWorkspaceName("AlphaWin")
        let pane1 = try XCTUnwrap(model1.newTab(
            cwd: tempDir1.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        let model2 = WorkspaceModel(cwd: tempDir2.path, defaults: defaults, startShell: false, sessionStore: store2)
        _ = try model2.setWorkspaceName("BetaWin")
        let pane2 = try XCTUnwrap(model2.newTab(
            cwd: tempDir2.path,
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        ))
        defer {
            model1.closeAll()
            model2.closeAll()
        }

        var stores: [WorkspaceSessionStore] = [store1, store2]
        var createdModels: [WorkspaceModel] = []
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []
        var windowCreatorCalls: [(dir: String, name: String?)] = []
        var scopedSessionCreatorCalls: [(anchorID: UUID?, dir: String, name: String?)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { stores.flatMap(\.sessions) }
        )
        coordinator.modelCatalogDiscoverer = { agent in
            FeishuAgentModelCatalog.staticFallback(for: agent)
        }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.windowCreator = { dir, name in
            windowCreatorCalls.append((dir, name))
            let newStore = WorkspaceSessionStore()
            let newModel = WorkspaceModel(cwd: dir, defaults: defaults, startShell: false, sessionStore: newStore)
            if let name { _ = try? newModel.setWorkspaceName(name) }
            _ = newModel.newTab(
                cwd: dir,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: name,
                focus: true
            )
            stores.append(newStore)
            createdModels.append(newModel)
            return newModel
        }
        coordinator.scopedSessionCreator = { anchor, dir, name in
            scopedSessionCreatorCalls.append((anchor?.controlID, dir, name))
            let targetAnchor = anchor ?? model1
            let created = targetAnchor.createSession(name: name, cwd: dir, select: true)
            if created.focusedPane == nil {
                _ = created.newTab(
                    cwd: dir,
                    command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                    label: name,
                    focus: true
                )
            }
            createdModels.append(created)
            return created
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_mw",
            appSecret: "sec_mw",
            targetID: "oc_mw",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_owner_mw"
        ))

        // 1. Opening launcher across two independent windows shows [Window 1] / [Window 2] tags & `new_window` option.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_mw_new",
            messageID: "om_mw_new",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_mw",
            chatType: "p2p",
            senderOpenID: "ou_owner_mw",
            text: "new"
        )))
        XCTAssertEqual(mockMessaging.postedCards.count, 1)
        let cardID = mockMessaging.postedCards[0].id
        let cardRaw = String(decoding: mockMessaging.postedCards[0].data, as: UTF8.self)
        XCTAssertTrue(cardRaw.contains(L(format: "Window %d", 1)), "Multi-window launcher must prefix sessions in Window 1")
        XCTAssertTrue(cardRaw.contains(L(format: "Window %d", 2)), "Multi-window launcher must prefix sessions in Window 2")
        XCTAssertTrue(cardRaw.contains("\"value\":\"new_window\""))
        XCTAssertTrue(cardRaw.contains("\"value\":\"new_session\""))
        XCTAssertEqual(pane1.isClosed, false)
        XCTAssertEqual(pane2.isClosed, false)

        // 2. Selecting `new_window` switches the launcher form header and preserves selection.
        let selectWinResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_mw_sel_win",
            openMessageID: cardID,
            openChatID: "oc_dm_mw",
            operatorOpenID: "ou_owner_mw",
            value: ["op": "launcher_select_session", "option": "new_window"]
        )))
        let updatedCardObj = try XCTUnwrap((selectWinResp?["card"] as? [String: Any])?["data"] as? [String: Any])
        let updatedRaw = String(decoding: try JSONSerialization.data(withJSONObject: updatedCardObj), as: UTF8.self)
        XCTAssertTrue(updatedRaw.contains("\"initial_option\":\"new_window\""))
        XCTAssertTrue(updatedRaw.contains(L("New Window Directory & Name")))

        // 3. Submitting with `new_window` invokes `windowCreator` (creating a 3rd isolated store) and delivers the prompt.
        let submitWinResp = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt_mw_submit_win",
            openMessageID: cardID,
            openChatID: "oc_dm_mw",
            operatorOpenID: "ou_owner_mw",
            value: ["op": "launcher_submit", "session_target": "new_window"],
            formValue: [
                "session_target": "new_window",
                "custom_cwd": tempDir2.path,
                "session_name": "FreshWindow3",
                "initial_prompt": "Inspect window 3 workspace"
            ]
        )))
        XCTAssertEqual((submitWinResp?["toast"] as? [String: Any])?["type"] as? String, "success")
        XCTAssertEqual(windowCreatorCalls.count, 1)
        XCTAssertEqual(windowCreatorCalls.first?.name, "FreshWindow3")
        XCTAssertEqual(scopedSessionCreatorCalls.count, 0)
        XCTAssertEqual(stores.count, 3)
        XCTAssertEqual(store1.sessions.map(\.controlID), [model1.controlID])
        XCTAssertEqual(store2.sessions.map(\.controlID), [model2.controlID])
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].paneID, createdModels.first?.focusedPane?.id)
        for m in createdModels { m.closeAll() }
    }

    @MainActor
    func testResumeSuppressesHistoricalMessagesAndStreamsOnlyNewTurns() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane1 = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane1.title = "Claude Code"
        try await waitForProcess(in: pane1)

        let pane2 = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code 2"
        ))
        pane2.title = "Claude Code"
        try await waitForProcess(in: pane2)

        var screen1 = """
        > First live question
        ⏺ Initial answer before resume.
        """
        var screen2 = """
        $ claude --resume abc123
        > Historical prompt A
        ⏺ Historical reply A
        > Historical prompt B
        ⏺ Historical reply B
        """
        var deliveredPrompts: [(paneID: UUID, text: String, submit: Bool)] = []

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { pane in
            if pane.id == pane1.id { return screen1 }
            if pane.id == pane2.id { return screen2 }
            return ""
        }
        coordinator.textDeliveryObserver = { paneID, text, submit in
            deliveredPrompts.append((paneID, text, submit))
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_resume_test",
            appSecret: "sec_resume_test",
            targetID: "oc_chat_resume",
            receiveIDType: .chatID,
            domain: .feishu,
            allowInboundControl: true,
            ownerOpenID: "ou_owner"
        ))

        // Subcase A: Bind pane1 with one active turn, then simulate local `/resume` picker + multi-chunk historical dump.
        let rawBinding1 = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: true, allowCreateTopic: true)
        let binding1 = try XCTUnwrap(rawBinding1)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        let repliesAfterInitialBind = mockMessaging.repliedCards.count
        let patchesAfterInitialBind = mockMessaging.patchedCards.count

        // Interactive `/resume` session picker screen must not post any reply cards.
        screen1 = """
        Resume Session
        Select a conversation to resume
        ❯ 1. Fix bug in networking (2 hours ago)
          2. Refactor parser (yesterday)
        Enter to confirm · Esc to cancel
        """
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: false, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesAfterInitialBind)

        // Chunk 1 of resumed historical turns must be absorbed completely without posting or patching historical turn cards.
        screen1 = """
        > Old question 1
        ⏺ Old answer 1
        > Old question 2
        ⏺ Old answer 2
        """
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: false, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesAfterInitialBind)
        XCTAssertEqual(
            mockMessaging.patchedCards.dropFirst(patchesAfterInitialBind).filter { $0.messageID != binding1.rootMessageID }.count,
            0
        )

        // Chunk 2 of resumed historical turns arriving during settle window must also be absorbed.
        screen1 = """
        > Old question 2
        ⏺ Old answer 2
        > Old question 3
        ⏺ Old answer 3
        """
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: false, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesAfterInitialBind)

        // Now a genuinely new turn starts (`✽ Working…` + new prompt/reply): ONLY the new turn should stream!
        screen1 = """
        > Old question 2
        ⏺ Old answer 2
        > Old question 3
        ⏺ Old answer 3
        > Post-resume fresh question
        ✽ Working… (esc to interrupt)
        ⏺ Here is the fresh answer after resuming.
        """
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesAfterInitialBind + 1)
        let postResumeCardStr = String(decoding: mockMessaging.repliedCards.last!.data, as: UTF8.self)
        XCTAssertTrue(postResumeCardStr.contains("Here is the fresh answer after resuming."))
        XCTAssertFalse(postResumeCardStr.contains("Old question 1"))
        XCTAssertFalse(postResumeCardStr.contains("Old question 2"))
        XCTAssertFalse(postResumeCardStr.contains("Old question 3"))

        // Subcase B: Inbound Feishu `/resume <session-id>` command posts one sealed confirmation card, skips dumped history, and streams follow-up prompt.
        let repliesBeforeInboundResume = mockMessaging.repliedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_inbound_resume",
            messageID: "om_inbound_resume",
            rootID: binding1.rootMessageID,
            parentID: binding1.streamingMessageID,
            chatID: "oc_chat_resume",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "/resume session-abc-123"
        )))
        XCTAssertEqual(deliveredPrompts.last?.paneID, pane1.id)
        XCTAssertEqual(deliveredPrompts.last?.text, "/resume session-abc-123")
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeInboundResume + 1)
        let confirmCard = mockMessaging.repliedCards.last!
        let confirmCardStr = String(decoding: confirmCard.data, as: UTF8.self)
        XCTAssertTrue(confirmCardStr.contains("<text_tag color='neutral'>"))
        XCTAssertTrue(
            confirmCardStr.contains(L("Resume command sent to terminal. Historical messages are skipped; only new messages after resuming will sync here.")),
            confirmCardStr
        )

        // Simulated resumed historical dump after Feishu `/resume` must produce zero new cards or patches to confirmCard.
        let patchesBeforeResumedDump = mockMessaging.patchedCards.count
        screen1 = """
        > Resumed Q1
        ⏺ Resumed A1
        > Resumed Q2
        ⏺ Resumed A2
        """
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: false, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforeInboundResume + 1)
        XCTAssertEqual(mockMessaging.patchedCards.count, patchesBeforeResumedDump)
        XCTAssertFalse(mockMessaging.patchedCards.contains { $0.messageID == confirmCard.id })

        // Follow-up Feishu prompt after `/resume` streams only the new output cleanly.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_after_resume_prompt",
            messageID: "om_after_resume_prompt",
            rootID: binding1.rootMessageID,
            parentID: confirmCard.id,
            chatID: "oc_chat_resume",
            chatType: "group",
            senderOpenID: "ou_owner",
            text: "Continue feature work"
        )))
        let followUpReplyID = try XCTUnwrap(mockMessaging.repliedCards.last?.id)
        screen1 += "\n> Continue feature work\n⏺ Continuing feature work now."
        _ = try await coordinator.syncPaneInternal(pane: pane1, in: model, force: true, allowCreateTopic: true)
        let followUpPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == followUpReplyID })
        let followUpStr = String(decoding: followUpPatch.data, as: UTF8.self)
        XCTAssertTrue(followUpStr.contains("Continuing feature work now."))
        XCTAssertFalse(followUpStr.contains("Resumed A1"))

        // Subcase C: Initial bind on `claude --resume abc123` with pre-existing multi-turn history must suppress historical replay.
        let repliesBeforePane2 = mockMessaging.repliedCards.count
        let rawBinding2 = try await coordinator.syncPaneInternal(pane: pane2, in: model, force: true, allowCreateTopic: true)
        XCTAssertNotNil(rawBinding2)
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBeforePane2 + 1)
        let pane2InitialCardStr = String(decoding: mockMessaging.repliedCards.last!.data, as: UTF8.self)
        XCTAssertFalse(pane2InitialCardStr.contains("Historical prompt A"))
        XCTAssertFalse(pane2InitialCardStr.contains("Historical reply B"))

        screen2 += "\n> Brand new prompt C\n⏺ Brand new reply C"
        _ = try await coordinator.syncPaneInternal(pane: pane2, in: model, force: true, allowCreateTopic: true)
        let pane2FollowUpPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == mockMessaging.repliedCards.last?.id })
        let pane2FollowUpStr = String(decoding: pane2FollowUpPatch.data, as: UTF8.self)
        XCTAssertTrue(pane2FollowUpStr.contains("Brand new reply C"))
        XCTAssertFalse(pane2FollowUpStr.contains("Historical reply A"))
    }

    @MainActor
    func testSealedCardsStayImmutableAcrossTitleChangesAndLongScrollbackCompaction() async throws {
        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(
            cwd: "/tmp",
            command: .testAgent(),
            label: "Claude Code"
        ))
        pane.title = "✳ Dynamic Title 1"
        try await waitForProcess(in: pane)

        var currentScreenLines: [String] = [
            "⏺ Narrative update number 1",
            "  detail line 1"
        ]
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        defer { coordinator.stop() }
        coordinator.terminalCaptureProvider = { _ in
            currentScreenLines.joined(separator: "\n")
        }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_compact_test",
            appSecret: "sec_compact_test",
            targetID: "oc_chat_compact",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        // Tick 1 creates Topic Root + Segment 1 card (`om_seg_1`).
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)

        var patchCountSnapshotAtSeal: [String: Int] = [:]

        for step in 2...8 {
            // Start a fresh turn at each step so turns seal sequentially (`om_seg_1`...`om_seg_7` -> `om_seg_8`)
            // while testing collapsible tools, chronological narratives, title churn, and scrollback compaction.
            currentScreenLines.append("> Run turn \(step)")
            if step % 2 == 0 {
                currentScreenLines.append("⏺ Read(File\(step).swift)")
                currentScreenLines.append("  ⎿ Read \(step * 10) lines")
            } else {
                currentScreenLines.append("⏺ Narrative update number \(step)")
                currentScreenLines.append("  detail line \(step)")
            }
            // Also simulate terminal scroll-up trimming top lines on steps 7 and 8 while compaction is active.
            if step >= 7, currentScreenLines.count > 6 {
                currentScreenLines.removeFirst(3)
            }
            // Dynamic title churn MUST NOT trigger re-patching of already sealed cards!
            pane.title = "✳ Dynamic Title \(step)"

            _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)

            let sealedCardID = mockMessaging.repliedCards[step - 2].id
            let countRightAfterSeal = mockMessaging.patchedCards.filter { $0.messageID == sealedCardID }.count
            XCTAssertGreaterThanOrEqual(countRightAfterSeal, 1, "Card \(sealedCardID) should be sealed when step \(step) begins")
            if patchCountSnapshotAtSeal[sealedCardID] == nil {
                patchCountSnapshotAtSeal[sealedCardID] = countRightAfterSeal
            }

            // Assert NONE of the previously sealed cards received any extra patch after the tick that sealed them.
            for (previouslySealedID, expectedCount) in patchCountSnapshotAtSeal {
                let currentCount = mockMessaging.patchedCards.filter { $0.messageID == previouslySealedID }.count
                XCTAssertEqual(
                    currentCount,
                    expectedCount,
                    "Sealed card \(previouslySealedID) must stay immutable across title churn and compaction at step \(step)"
                )
            }
        }

        XCTAssertEqual(mockMessaging.repliedCards.count, 8)
        for segmentNum in 2...8 {
            let replyStr = String(decoding: mockMessaging.repliedCards[segmentNum - 1].data, as: UTF8.self)
            XCTAssertTrue(
                replyStr.contains(L(format: "Segment %d", segmentNum)),
                "Reply card \(segmentNum) must keep monotonic index \(segmentNum): \(replyStr)"
            )
        }

        // Exiting the pane patches only the unsealed final card (#8) and leaves sealed cards #1..#7 untouched.
        pane.close()
        await coordinator.tickStreamingLoop()
        for (sealedID, expectedCount) in patchCountSnapshotAtSeal {
            let currentCount = mockMessaging.patchedCards.filter { $0.messageID == sealedID }.count
            XCTAssertEqual(currentCount, expectedCount, "Exit finalization must not re-patch sealed card \(sealedID)")
        }
        let seg8ExitPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == mockMessaging.repliedCards[7].id })
        let seg8ExitStr = String(decoding: seg8ExitPatch.data, as: UTF8.self)
        XCTAssertTrue(seg8ExitStr.contains(L(format: "Segment %d", 8)))
    }

    func testCardSummaryExcludesThinkingFencesAndUsesSubstantiveNarrative() throws {
        let blockID = "block:11111111-2222-3333-4444-555555555555"
        let terminalText = """
        ▸ Thought for 6s, 772 tokens
        ● Read(Package.swift)
        The working tree reflects an older commit (2043d8adbf) than the current HEAD and remote tracking branch. The deletion of several diagnostic scripts happened earlier.
        ```swift
        let x = 1
        ```
        """
        let card = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Antigravity CLI",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .idle,
            terminalText: terminalText,
            blockID: blockID,
            allowInboundControl: true
        )

        let config = try XCTUnwrap(card["config"] as? [String: Any])
        let summaryObj = try XCTUnwrap(config["summary"] as? [String: Any])
        let summaryContent = try XCTUnwrap(summaryObj["content"] as? String)
        XCTAssertFalse(summaryContent.contains("Thought for"), "Summary must never include thinking header: \(summaryContent)")
        XCTAssertFalse(summaryContent.contains("772 tokens"))
        XCTAssertFalse(summaryContent.contains("```"), "Summary must never use closing code fence: \(summaryContent)")
        XCTAssertTrue(
            summaryContent.contains("The deletion of several"),
            "Summary should preserve >100 chars of substantive narrative rather than chopping early at 72 chars: \(summaryContent)"
        )

        let body = try XCTUnwrap(card["body"] as? [String: Any])
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        // Index 0 is the card title/status header markdown emitted by makeCardShell; body content starts at index 1
        XCTAssertGreaterThanOrEqual(elements.count, 3)
        XCTAssertEqual(elements[1]["tag"] as? String, "collapsible_panel")
        XCTAssertEqual(elements[1]["expanded"] as? Bool, false)
        let cardData = try JSONSerialization.data(withJSONObject: card)
        let cardJSON = String(decoding: cardData, as: UTF8.self)
        XCTAssertFalse(cardJSON.contains("Thought for 6s"))

        // When only hidden thinking has streamed so far, card summary & body fall back to prompt/placeholder without leaking Thought
        let thinkingOnlyCard = FeishuStreamingCardBuilder.buildTerminalSegmentCardObject(
            agentName: "Antigravity CLI",
            tabTitle: "Fugue",
            displayPath: "~/repos/Fugue",
            activityState: .working,
            terminalText: "Thought for 6s, 772 tokens",
            pendingPrompt: "检查为什么通知里有 Thought",
            blockID: blockID,
            allowInboundControl: true
        )
        let thinkingOnlySummary = try XCTUnwrap(((thinkingOnlyCard["config"] as? [String: Any])?["summary"] as? [String: Any])?["content"] as? String)
        XCTAssertFalse(thinkingOnlySummary.contains("Thought for 6s"))
        XCTAssertTrue(thinkingOnlySummary.contains("检查为什么通知里有 Thought"))
    }

    @MainActor
    func testAntigravityTrackADrivesCardTextInsteadOfNoisyScreen() async throws {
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

        // The screen carries agy's live spinner row (a thinking summary).
        var currentScreen = """
        > 检查构建
        ⢿  SECRET live thinking summary on the spinner row
        """
        var trackALines = ["> 检查构建", "", "  I'll check the build first.", "", "● Bash(swift build)"]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let firstCard = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(firstCard.contains("I'll check the build first."))
        XCTAssertFalse(firstCard.contains("SECRET"), "Live spinner/thinking text from the screen must never reach the card")

        // Screen redraws completely (as agy does on resize), Track A only appends: card grows, nothing vanishes.
        currentScreen = "⣾  Generating...\n────────────────────────────────────────\n>\n────────────────────────────────────────"
        trackALines += ["", "  Build passed."]
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let patched = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertEqual(mockMessaging.repliedCards.count, 1)
        XCTAssertTrue(patched.contains("I'll check the build first."))
        XCTAssertTrue(patched.contains("Build passed."))
        XCTAssertTrue(patched.contains("collapsible_panel"))
        XCTAssertFalse(patched.contains("Generating"))

        // A live approval prompt only exists on the screen; it is appended so the user can still act on it.
        currentScreen = "Do you want to run swift test?\n❯ 1. Yes\n  2. No"
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let blocked = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(blocked.contains("Do you want to run swift test?"))
        XCTAssertTrue(blocked.contains("Build passed."))
    }

    @MainActor
    func testOutputVisibilityPreferencesPersistAndLiveSyncTogglesToolCallsAndThinking() async throws {
        let suite = TestDefaults.name("com.fugue.tests.feishu.output-visibility.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removeTestSuite(named: suite) }

        // 1. Defaults & legacy JSON backward compatibility + round-trip persistence.
        let standard = FeishuBridgePreferences.standard
        XCTAssertTrue(standard.showToolCalls)
        XCTAssertFalse(standard.showThinkingProcess)
        XCTAssertEqual(standard.outputDisplayOptions, FeishuOutputDisplayOptions(showToolCalls: true, showThinkingProcess: false))

        let legacyData = Data(#"{"format":"fugue-feishu-bridge-v1","enabled":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(FeishuBridgePreferences.self, from: legacyData)
        XCTAssertTrue(decodedLegacy.showToolCalls)
        XCTAssertFalse(decodedLegacy.showThinkingProcess)

        var custom = standard
        custom.showToolCalls = false
        custom.showThinkingProcess = true
        let roundTripped = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(custom))
        XCTAssertFalse(roundTripped.showToolCalls)
        XCTAssertTrue(roundTripped.showThinkingProcess)
        XCTAssertEqual(roundTripped.json["showToolCalls"] as? Bool, false)
        XCTAssertEqual(roundTripped.json["showThinkingProcess"] as? Bool, true)

        // 2. Live sync respects showToolCalls / showThinkingProcess and re-syncs bound cards when toggled.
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

        let trackALines = [
            "> 检查构建缓存",
            "",
            "  💭 Checking build cache directories before running tests.",
            "",
            "● Bash(swift build)",
            "",
            "  Build passed."
        ]

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in "> 检查构建缓存" }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            showToolCalls: true,
            showThinkingProcess: false
        ))

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let initialCard = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(initialCard.contains("collapsible_panel"), "Tool calls must render when showToolCalls is enabled")
        XCTAssertFalse(initialCard.contains("Checking build cache"), "Thinking summary must stay hidden when showThinkingProcess is disabled")
        XCTAssertTrue(initialCard.contains("Build passed."))

        // Turn OFF tool calls -> card updates to hide tool calls while keeping narrative.
        coordinator.updatePreferences { $0.showToolCalls = false }
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let noToolsCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(noToolsCard.contains("collapsible_panel"), "Tool calls must be hidden when showToolCalls is disabled")
        XCTAssertFalse(noToolsCard.contains("swift build"))
        XCTAssertFalse(noToolsCard.contains("Checking build cache"))
        XCTAssertTrue(noToolsCard.contains("Build passed."))

        // Turn ON thinking process -> card updates to include subtle grey thinking summary, still without tool calls.
        coordinator.updatePreferences { $0.showThinkingProcess = true }
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let thinkingCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertFalse(thinkingCard.contains("collapsible_panel"))
        XCTAssertTrue(thinkingCard.contains("<font color='grey'>💭 Checking build cache directories before running tests.</font>"))
        XCTAssertTrue(thinkingCard.contains("Build passed."))

        // Disconnecting preserves user's output visibility choices.
        coordinator.disconnectBot()
        XCTAssertFalse(coordinator.preferences.showToolCalls)
        XCTAssertTrue(coordinator.preferences.showThinkingProcess)
    }

    @MainActor
    func testEmptyTrackAFallsBackToTrackBUntilStructuredLinesAppear() async throws {
        let suite = TestDefaults.name("com.fugue.tests.feishu.tracka-empty-fallback.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removeTestSuite(named: suite) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/tmp",
            command: .testAgent("codex")
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "Codex"
        try await waitForProcess(in: pane)

        var trackALines: [String] = []
        let screenText = "› hi\n• Hi from Track B PTY fallback!"

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        // While Track A returns empty `[]` (e.g. unparsed schema or unflushed rollout), Track B PTY output stays visible.
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let fallbackCard = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(fallbackCard.contains("Hi from Track B PTY fallback!"), "Empty Track A must fall back to Track B instead of blanking out the card")

        // Once Track A produces structured lines, sync seamlessly transitions to Track A.
        trackALines = ["> hi", "", "  Hi from structured Track A!"]
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let upgradedCard = String(decoding: try XCTUnwrap(mockMessaging.patchedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(upgradedCard.contains("Hi from structured Track A!"))
        XCTAssertFalse(upgradedCard.contains("Hi from Track B PTY fallback!"))
    }

    @MainActor
    func testTrackAStreamDoesNotDuplicateTrailingNumberedListOrApprovalShapedReplyFromScreen() async throws {
        let suite = TestDefaults.name("com.fugue.tests.feishu.tracka-no-duplicate-tail.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removeTestSuite(named: suite) }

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

        func occurrenceCount(of needle: String, in haystack: String) -> Int {
            guard !needle.isEmpty else { return 0 }
            var count = 0
            var searchStart = haystack.startIndex
            while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
                count += 1
                searchStart = range.upperBound
            }
            return count
        }

        func cardBodyMarkdown(_ data: Data) throws -> String {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let body = try XCTUnwrap(json["body"] as? [String: Any])
            let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
            return elements.dropFirst().compactMap { $0["content"] as? String }.joined(separator: "\n\n")
        }

        // Bind topic with an initial turn, then stream a turn whose reply ends with a numbered Markdown list
        // (matching the real session where the pane is already bound before the reply arrives).
        var trackALines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n开始排查\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "已就绪。"]
        ])
        var currentScreen = "> 开始排查\n● 已就绪。"

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mockMessaging,
            modelsProvider: { [model] }
        )
        coordinator.terminalCaptureProvider = { _ in currentScreen }
        coordinator.trackAStreamLinesProvider = { _ in trackALines }
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test",
            appSecret: "sec_test",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu
        ))

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)

        // 1. Exact reproduction: Track A assistant reply ends with a numbered Markdown list,
        //    while Track B (agy PTY) displays the same indented list (without backticks) above the composer.
        let replyText = """
        接下来需要我做哪几步？
        1. 直接帮你把上面这 3 条 `claude --resume` 发到对应的现有 Fugue tab 里恢复它们；
        2. 把这次修复提交并推到分支/提 MR（当前改动仅在本地工作区，尚未重编或重启正在运行的 Fugue）。
        """
        trackALines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n开始排查\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "已就绪。"],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n修好后告诉我\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "content": replyText]
        ])
        currentScreen = """
        接下来需要我做哪几步？

          1. 直接帮你把上面这 3 条 claude --resume 发到对应的现有 Fugue tab 里恢复它们；
          2. 把这次修复提交并推到分支/提 MR（当前改动仅在本地工作区，尚未重编或重启正在运行的 Fugue）。
        ────────────────────────────────────────
        >
        ────────────────────────────────────────
        """

        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let firstCardBody = try cardBodyMarkdown(try XCTUnwrap(mockMessaging.repliedCards.last?.data))
        XCTAssertEqual(
            occurrenceCount(of: "直接帮你把上面这 3 条", in: firstCardBody),
            1,
            "Trailing numbered list item 1 must appear once in Feishu card body, not duplicated from Track B: \(firstCardBody)"
        )
        XCTAssertEqual(
            occurrenceCount(of: "把这次修复提交并推到分支/提 MR", in: firstCardBody),
            1,
            "Trailing numbered list item 2 must appear once in Feishu card body, not duplicated from Track B: \(firstCardBody)"
        )
        XCTAssertTrue(
            firstCardBody.contains("接下来需要我做哪几步？\n\u{00A0}\u{00A0}1. 直接帮你把上面这 3 条"),
            "Numbered list must stay in the same narrative block without a spurious blank-line split: \(firstCardBody)"
        )

        // 2. Defense-in-depth: even when an assistant reply itself ends with an approval-shaped
        //    question (`Would you like to ...?` + numbered options, markdown-stripped & soft-wrapped on PTY),
        //    Track B live-prompt merging must not duplicate text already present at the tail of Track A.
        let approvalShapedReply = """
        Would you like to merge `MR !90` into main now?
        1. Merge directly into main
        2. Wait for CI review first
        """
        trackALines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n开始排查\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "已就绪。"],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n修好后告诉我\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "content": approvalShapedReply]
        ])
        currentScreen = """
        Would you like to merge MR !90 into main now?
          1. Merge directly
             into main
          2. Wait for CI review first
        """
        let livePromptForCase2 = FeishuBridgeSyncEngine.liveInteractivePromptLines(
            in: FeishuTerminalOutputSegmenter.cleanTerminalLines(from: currentScreen)
        )
        XCTAssertFalse(livePromptForCase2.isEmpty, "Precondition: approval-shaped reply must trigger Track B live prompt extraction so Layer 2 dedup is exercised")
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let secondCardBody = try cardBodyMarkdown(try XCTUnwrap(mockMessaging.patchedCards.last?.data))
        XCTAssertEqual(
            occurrenceCount(of: "into main now?", in: secondCardBody),
            1,
            "Approval-shaped question already at the tail of Track A must not be duplicated from Track B: \(secondCardBody)"
        )
        XCTAssertEqual(
            occurrenceCount(of: "Wait for CI review first", in: secondCardBody),
            1,
            "Approval-shaped options already at the tail of Track A must not be duplicated from Track B: \(secondCardBody)"
        )

        // 3. When Track A has the question text and Track B adds live interactive cursor choices below it,
        //    the question is NOT duplicated while the new cursor choices ARE appended.
        currentScreen = """
        Would you like to merge MR !90 into main now?
        ❯ 1. Yes, merge now
          2. No (esc)
        """
        trackALines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n开始排查\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "已就绪。"],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n修好后告诉我\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "content": "Would you like to merge `MR !90` into main now?"]
        ])
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: false)
        let thirdCardBody = try cardBodyMarkdown(try XCTUnwrap(mockMessaging.patchedCards.last?.data))
        XCTAssertEqual(
            occurrenceCount(of: "into main now?", in: thirdCardBody),
            1,
            "Question line already at the tail of Track A must not be duplicated before live TUI choices: \(thirdCardBody)"
        )
        XCTAssertTrue(thirdCardBody.contains("Yes, merge now"), "Live TUI choices must still be appended: \(thirdCardBody)")
        XCTAssertTrue(thirdCardBody.contains("No (esc)"), "Live TUI choices must still be appended: \(thirdCardBody)")

        // 4. Direct unit checks for `appendLiveInteractivePromptLines`:
        //    - Markdown links & record-bullet prefixes match Track A tail without duplicating.
        let linkTrackA = ["> check", "", "  Would you like to open [MR !90](https://example.org/demo/Fugue/merge_requests/90)?"]
        XCTAssertEqual(
            FeishuBridgeSyncEngine.appendLiveInteractivePromptLines(["● Would you like to open MR !90?"], to: linkTrackA),
            linkTrackA
        )
        //    - A live tool-approval prompt after a tool call MUST NOT be suppressed by an earlier turn's text.
        let afterToolTrackA = [
            "> turn 1",
            "",
            "  Do you want to proceed?",
            "",
            "> turn 2",
            "",
            "● Bash(rm -rf build)"
        ]
        let postToolPrompt = ["Do you want to proceed?", "❯ 1. Yes", "  2. No"]
        XCTAssertEqual(
            FeishuBridgeSyncEngine.appendLiveInteractivePromptLines(postToolPrompt, to: afterToolTrackA),
            afterToolTrackA + [""] + postToolPrompt
        )
    }

}
