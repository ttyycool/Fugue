import Foundation
import FugueCodingAgents
import FugueControlProtocol
import XCTest
@testable import Fugue

final class FeishuAgentAskTests: XCTestCase {

    // MARK: - Protocol & Adapter Parsing

    func testClaudeAskAdapterParsesPreAndPostToolUseAndFailure() throws {
        let prePayload: [String: Any] = [
            "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "tool_input": [
                "questions": [
                    [
                        "header": "Database",
                        "question": "Which database should we use?",
                        "multiSelect": false,
                        "options": [
                            ["label": "SQLite (Recommended)", "description": "Zero-config embedded file"],
                            ["label": "PostgreSQL", "description": "Full server database"],
                        ],
                    ],
                    [
                        "header": "Features",
                        "question": "Which features do you want?",
                        "multiSelect": true,
                        "options": [
                            ["label": "Auth"],
                            ["label": "Search"],
                            ["label": "Audit Logs"],
                        ],
                    ],
                ]
            ],
        ]
        let preData = try JSONSerialization.data(withJSONObject: prePayload)
        let parsed = try XCTUnwrap(AgentAskAdapter.parseClaudePreToolUse(data: preData))
        XCTAssertEqual(parsed.agent, "claude")
        XCTAssertEqual(parsed.hookEventName, "PreToolUse")
        XCTAssertEqual(parsed.callID, "toolu_claude_1")
        XCTAssertEqual(parsed.questions.count, 2)
        XCTAssertEqual(parsed.questions[0].header, "Database")
        XCTAssertEqual(parsed.questions[0].options[0].description, "Zero-config embedded file")
        XCTAssertTrue(parsed.questions[1].multiSelect)

        let postPayload: [String: Any] = [
            "hook_event_name": "PostToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "tool_response": [
                "answers": [
                    "Which database should we use?": "SQLite (Recommended)",
                ],
            ],
        ]
        let postParsed = try XCTUnwrap(
            AgentAskAdapter.parseClaudePostToolUse(data: try JSONSerialization.data(withJSONObject: postPayload))
        )
        XCTAssertEqual(postParsed.callID, "toolu_claude_1")
        XCTAssertFalse(postParsed.failed)
        XCTAssertEqual(postParsed.answerSummary, "SQLite (Recommended)")

        let failPayload: [String: Any] = [
            "hook_event_name": "PostToolUseFailure",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_claude_1",
            "error": "User cancelled",
        ]
        let failParsed = try XCTUnwrap(
            AgentAskAdapter.parseClaudePostToolUse(data: try JSONSerialization.data(withJSONObject: failPayload))
        )
        XCTAssertEqual(failParsed.callID, "toolu_claude_1")
        XCTAssertTrue(failParsed.failed)
    }

    func testAntigravityAskAdapterParsesPreAndPostToolUse() throws {
        let prePayload: [String: Any] = [
            "hookEventName": "PreToolUse",
            "toolCall": [
                "id": "call-agy-1",
                "name": "ask_question",
                "args": [
                    "questions": [
                        [
                            "question": "Pick storage engine",
                            "options": ["(Recommended) SQLite", "DuckDB", "SQLite"],
                            "is_multi_select": false,
                        ],
                        [
                            "question": "Extra modules",
                            "options": ["Metrics", "Tracing"],
                            "is_multi_select": true,
                        ],
                    ]
                ],
            ],
        ]
        let parsed = try XCTUnwrap(
            AgentAskAdapter.parseAgyPreToolUse(data: try JSONSerialization.data(withJSONObject: prePayload))
        )
        XCTAssertEqual(parsed.agent, "agy")
        XCTAssertEqual(parsed.callID, "call-agy-1")
        XCTAssertEqual(parsed.questions.count, 2)
        // Positional keys protect against duplicate labels in agy.
        XCTAssertEqual(parsed.questions[0].options.map(\.key), ["1", "2", "3"])

        let postSuccess: [String: Any] = [
            "hookEventName": "PostToolUse",
            "toolCall": ["id": "call-agy-1", "name": "ask_question"],
        ]
        let okParsed = try XCTUnwrap(
            AgentAskAdapter.parseAgyPostToolUse(data: try JSONSerialization.data(withJSONObject: postSuccess))
        )
        XCTAssertEqual(okParsed.callID, "call-agy-1")
        XCTAssertFalse(okParsed.failed)

        let postCancel: [String: Any] = [
            "hookEventName": "PostToolUse",
            "toolCall": ["id": "call-agy-1", "name": "ask_question"],
            "error": "cancelled by user",
        ]
        let cancelParsed = try XCTUnwrap(
            AgentAskAdapter.parseAgyPostToolUse(data: try JSONSerialization.data(withJSONObject: postCancel))
        )
        XCTAssertEqual(cancelParsed.callID, "call-agy-1")
        XCTAssertTrue(cancelParsed.failed)
    }

    func testCodexRolloutExtractorDetectsPendingRequestUserInputAndClearsOnOutputOrTurnComplete() throws {
        let adapter = CodexAgentAdapter(agent: .codex)
        let argsJSON = #"{"questions":[{"id":"db","header":"Storage","question":"Choose storage","options":[{"label":"SQLite","description":"Local file"},{"label":"Postgres","description":"Server"}]},{"id":"notes","question":"Any extra constraints?","options":null}]}"#

        let rawSteps: [[String: Any]] = [
            ["type": "event_msg", "payload": ["type": "user_message", "message": "Design storage"]],
            [
                "type": "response_item",
                "payload": [
                    "type": "function_call",
                    "call_id": "call_codex_1",
                    "name": "request_user_input",
                    "arguments": argsJSON,
                ],
            ],
        ]
        let reducedPending = rawSteps.compactMap { adapter.reduceStep($0) }
        let pendingSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedPending, fileAgeSeconds: 1.0))
        let pending = try XCTUnwrap(pendingSummary.pendingUserInput)
        XCTAssertEqual(pending.callID, "call_codex_1")

        let questions = try XCTUnwrap(AgentAskAdapter.parseCodexRequestUserInput(argumentsJSON: pending.argumentsJSON))
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(questions[0].id, "db")
        XCTAssertEqual(questions[0].options.count, 2)
        XCTAssertTrue(questions[1].isTextOnly)

        // Secret questions must be rejected (never sent to chat).
        XCTAssertNil(AgentAskAdapter.parseCodexRequestUserInput(
            argumentsJSON: #"{"questions":[{"id":"sec","question":"Enter API key","isSecret":true}]}"#
        ))

        // Matching function_call_output clears pendingUserInput.
        let answeredSteps = rawSteps + [[
            "type": "response_item",
            "payload": [
                "type": "function_call_output",
                "call_id": "call_codex_1",
                "output": "very large output dropped by reduceStep",
            ],
        ]]
        let reducedAnswered = answeredSteps.compactMap { adapter.reduceStep($0) }
        let answeredSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedAnswered, fileAgeSeconds: 1.0))
        XCTAssertNil(answeredSummary.pendingUserInput)

        // task_complete also clears pendingUserInput.
        let completedSteps = rawSteps + [[
            "type": "event_msg",
            "payload": ["type": "task_complete"],
        ]]
        let reducedCompleted = completedSteps.compactMap { adapter.reduceStep($0) }
        let completedSummary = try XCTUnwrap(adapter.summarizeLatestTurn(reducedCompleted, fileAgeSeconds: 1.0))
        XCTAssertNil(completedSummary.pendingUserInput)
    }

    func testAskHookCommandIsNonBlockingForPreAndPostToolUse() throws {
        let claudePreStdin = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion",
            "tool_use_id": "toolu_99",
            "tool_input": [
                "questions": [[
                    "question": "Proceed with migration?",
                    "multiSelect": false,
                    "options": [["label": "Yes"], ["label": "No"]],
                ]]
            ],
        ])

        // Outside Fugue -> zero IPC, exit 0.
        var calledExchange = false
        let outsideCode = AgentAskHookCommand.run(
            arguments: ["--agent", "claude", "--phase", "pre"],
            environment: [:],
            stdinData: claudePreStdin,
            exchange: { _, _ in calledExchange = true; return [:] }
        )
        XCTAssertEqual(outsideCode, 0)
        XCTAssertFalse(calledExchange)

        // Inside Fugue PreToolUse -> sends synchronous ask_open and exits 0 immediately.
        let paneID = UUID().uuidString
        let env = [
            ControlProtocolConstants.paneEnvKey: paneID,
            ControlProtocolConstants.socketEnvKey: "/tmp/mock.sock",
        ]
        var capturedRequest: LocalControlRequest?
        let preCode = AgentAskHookCommand.run(
            arguments: ["--agent", "claude", "--phase", "pre"],
            environment: env,
            stdinData: claudePreStdin,
            exchange: { req, _ in
                capturedRequest = req
                return ["ok": true, "protocol": 1, "accepted": true]
            }
        )
        XCTAssertEqual(preCode, 0)
        XCTAssertEqual(capturedRequest?.op, "ask_open")
        XCTAssertEqual(capturedRequest?.block, "block:" + paneID)
        XCTAssertEqual(capturedRequest?.args?["call_id"]?.jsonObjectValue as? String, "toolu_99")

        // Inside Fugue PostToolUse -> sends synchronous ask_close (phase auto-inferred when omitted).
        let agyPostStdin = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "PostToolUse",
            "toolCall": ["id": "call-agy-99", "name": "ask_question"],
            "error": "cancelled",
        ])
        capturedRequest = nil
        let postCode = AgentAskHookCommand.run(
            arguments: ["--agent", "agy"],
            environment: env,
            stdinData: agyPostStdin,
            exchange: { req, _ in
                capturedRequest = req
                return ["ok": true, "protocol": 1, "closed": true]
            }
        )
        XCTAssertEqual(postCode, 0)
        XCTAssertEqual(capturedRequest?.op, "ask_close")
        XCTAssertEqual(capturedRequest?.args?["call_id"]?.jsonObjectValue as? String, "call-agy-99")
        XCTAssertEqual(capturedRequest?.args?["failed"]?.jsonObjectValue as? Bool, true)
    }

    // MARK: - Card Builder & Unified Picker Keystrokes

    func testAskCardBuilderRendersQuickSingleChoiceMultiQuestionFormAndResolvedStates() throws {
        let singleQ = [AgentAskQuestion(
            id: "q0",
            header: "Deploy",
            prompt: "Choose environment",
            options: [
                AgentAskOption(key: "staging", label: "(Recommended) Staging", description: "Safe sandbox"),
                AgentAskOption(key: "prod", label: "Production", description: "Live users"),
            ]
        )]
        let quickData = try FeishuAskCardBuilder.buildPendingCardData(
            askID: "ask-quick-1",
            agentName: "Claude Code",
            workspaceName: "Fugue",
            tabTitle: "Repo",
            questions: singleQ,
            mentionOpenID: "ou_owner"
        )
        let quickJSON = try XCTUnwrap(String(data: quickData, encoding: .utf8))
        XCTAssertTrue(quickJSON.contains("\"ask_quick\""))
        XCTAssertFalse(quickJSON.contains("\"ask_passthrough\""))
        XCTAssertTrue(quickJSON.contains("Safe sandbox"))
        XCTAssertTrue(quickJSON.contains("primary_filled"))
        XCTAssertTrue(quickJSON.contains("<at id=ou_owner></at>"), "Feishu Card 2.0 markdown requires unquoted <at id=...>")
        XCTAssertFalse(quickJSON.contains("<at id=\\\"ou_owner\\\"></at>"), "Quoted <at id=\"...\"> breaks Feishu Card 2.0 @mention alerts")

        let multiQs = [
            singleQ[0],
            AgentAskQuestion(
                id: "q1",
                prompt: "Select checks",
                multiSelect: true,
                options: [AgentAskOption(key: "lint", label: "Lint"), AgentAskOption(key: "test", label: "Test")]
            ),
            AgentAskQuestion(id: "q2", prompt: "Release note", isTextOnly: true),
        ]
        let formData = try FeishuAskCardBuilder.buildPendingCardData(
            askID: "ask-form-1",
            agentName: "Codex",
            workspaceName: "Fugue",
            tabTitle: "Repo",
            questions: multiQs,
            mentionOpenID: "ou_owner_form"
        )
        let formJSON = try XCTUnwrap(String(data: formData, encoding: .utf8))
        XCTAssertTrue(formJSON.contains("select_static"))
        XCTAssertTrue(formJSON.contains("pick_0"))
        XCTAssertTrue(formJSON.contains("opt_1_0"))
        XCTAssertTrue(formJSON.contains("custom_2"))
        XCTAssertTrue(formJSON.contains("\"ask_submit\""))
        XCTAssertFalse(formJSON.contains("\"ask_passthrough\""))
        XCTAssertTrue(formJSON.contains("<at id=ou_owner_form></at>"))
        XCTAssertFalse(formJSON.contains("<at id=\\\"ou_owner_form\\\"></at>"))

        let resolvedData = try FeishuAskCardBuilder.buildResolvedCardData(
            agentName: "Claude Code",
            workspaceName: "Fugue",
            tabTitle: "Repo",
            questions: singleQ,
            resolution: .answeredInFeishu(AgentAskAnswer(kind: .answered, answersByQuestion: [["staging"]], customAnswers: [nil]))
        )
        let resolvedJSON = try XCTUnwrap(String(data: resolvedData, encoding: .utf8))
        XCTAssertTrue(resolvedJSON.contains("(Recommended) Staging"))
        XCTAssertTrue(resolvedJSON.contains("green"))

        let terminalData = try FeishuAskCardBuilder.buildResolvedCardData(
            agentName: "Claude Code",
            workspaceName: "Fugue",
            tabTitle: "Repo",
            questions: singleQ,
            resolution: .answeredInTerminal(summary: "Production")
        )
        let terminalJSON = try XCTUnwrap(String(data: terminalData, encoding: .utf8))
        XCTAssertTrue(terminalJSON.contains("Production"))
        XCTAssertTrue(terminalJSON.contains("blue"))
    }

    func testComputePickerActionsCoversClaudeAgyAndCodex() {
        let questions = [
            AgentAskQuestion(
                id: "q0",
                prompt: "Pick DB",
                options: [
                    AgentAskOption(key: "SQLite", label: "SQLite"),
                    AgentAskOption(key: "Postgres", label: "Postgres"),
                ]
            ),
            AgentAskQuestion(
                id: "q1",
                prompt: "Pick features",
                multiSelect: true,
                options: [
                    AgentAskOption(key: "Auth", label: "Auth"),
                    AgentAskOption(key: "Search", label: "Search"),
                    AgentAskOption(key: "Audit", label: "Audit"),
                ]
            ),
        ]
        let multiAnswer = AgentAskAnswer(
            kind: .answered,
            answersByQuestion: [["Postgres"], ["Auth", "Audit"]],
            customAnswers: [nil, nil]
        )

        // Claude multi-question: initial screen wait -> Q0 Down+Enter -> Q1 Space, Down×2, Space, Down×2 (to Next), Enter -> Review wait + Enter.
        let claudeActions = FeishuBridgeAskCoordinator.computePickerActions(
            kind: .claude,
            questions: questions,
            answer: multiAnswer
        )
        XCTAssertEqual(claudeActions, [
            .waitForScreen(["Type something", "Enter to select", "Esc to cancel", "Submit answers"], timeoutMs: 2_500),
            .key("down"),
            .key("enter"),
            .key("space"),
            .key("down"),
            .key("down"),
            .key("space"),
            .key("down"),
            .key("down"),
            .key("enter"),
            .waitForScreen(["Review your answers", "Submit answers"], timeoutMs: 3_000),
            .key("enter"),
        ])

        // Claude single-question: NO Review screen Enter!
        let claudeSingle = FeishuBridgeAskCoordinator.computePickerActions(
            kind: .claude,
            questions: [questions[0]],
            answer: AgentAskAnswer(kind: .answered, answersByQuestion: [["Postgres"]], customAnswers: [nil])
        )
        XCTAssertEqual(claudeSingle, [
            .waitForScreen(["Type something", "Enter to select", "Esc to cancel", "Submit answers"], timeoutMs: 2_500),
            .key("down"),
            .key("enter"),
        ])

        // Agy multi-question + write-in custom answer (no Review screen).
        let agyActions = FeishuBridgeAskCoordinator.computePickerActions(
            kind: .agy,
            questions: questions,
            answer: AgentAskAnswer(kind: .answered, answersByQuestion: [[], ["Search"]], customAnswers: ["DuckDB", nil])
        )
        XCTAssertEqual(agyActions, [
            .waitForScreen(["Write-in", "Question ", "1. "], timeoutMs: 2_500),
            .key("down"),
            .key("down"),
            .key("enter"),
            .text("DuckDB", submit: true),
            .key("down"),
            .key("space"),
            .key("enter"),
        ])

        // Codex custom + text-only.
        let codexQs = [
            questions[0],
            AgentAskQuestion(id: "q2", prompt: "Extra note", isTextOnly: true),
        ]
        let codexActions = FeishuBridgeAskCoordinator.computePickerActions(
            kind: .codex,
            questions: codexQs,
            answer: AgentAskAnswer(kind: .answered, answersByQuestion: [["Postgres"], []], customAnswers: [nil, "Ship tonight"])
        )
        XCTAssertEqual(codexActions, [
            .key("down"),
            .key("enter"),
            .text("Ship tonight", submit: true),
        ])
    }

    // MARK: - End-to-End Coordinator Tests (Simultaneous Dual-Surface for Claude, Agy & Codex)

    @MainActor
    func testSimultaneousDualSurfaceHookFlowFeishuFirstTerminalFirstCancelAndStopFallback() async throws {
        let suiteName = "fugue.tests.ask.hook.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let claudePane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        claudePane.title = "claude"
        try await waitForProcess(in: claudePane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        coordinator.askCoordinator.keystrokeDelaySeconds = 0
        coordinator.askCoordinator.interQuestionDelaySeconds = 0
        coordinator.askCoordinator.screenPollIntervalSeconds = 0
        coordinator.askCoordinator.sleepProvider = { _ in }

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_ask_test"
        prefs.appSecret = "sec_ask_test"
        prefs.targetID = "ou_owner_ask"
        prefs.ownerOpenID = "ou_owner_ask"
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)
        coordinator.terminalCaptureProvider = { _ in "> help\nWorking..." }

        var deliveredKeys: [String] = []
        var deliveredTexts: [(String, Bool)] = []
        coordinator.keyDeliveryObserver = { _, key in deliveredKeys.append(key) }
        coordinator.textDeliveryObserver = { _, text, submit in deliveredTexts.append((text, submit)) }

        let question = [AgentAskQuestion(
            id: "q0",
            prompt: "Choose build target",
            options: [
                AgentAskOption(key: "Debug", label: "Debug"),
                AgentAskOption(key: "Release", label: "Release"),
            ]
        )]

        // 1. Unbound pane -> ask_open is a silent no-op (no card posted).
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-unbound",
            questions: question
        )
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])
        XCTAssertTrue(mockMessaging.repliedCards.isEmpty)

        // Bind pane to Feishu topic.
        _ = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: claudePane.id))

        // 2. Feishu answers first -> settles card, drives Claude TUI keystrokes, and ignores the follow-up PostToolUse.
        do {
            deliveredKeys.removeAll()
            let beforeReplyCount = mockMessaging.repliedCards.count
            coordinator.handleIncomingAskOpen(
                paneID: claudePane.id,
                agent: "claude",
                hookEventName: "PreToolUse",
                callID: "call-claude-feishu-first",
                questions: question
            )
            try await waitUntil {
                mockMessaging.repliedCards.count > beforeReplyCount
                    && coordinator.askCoordinator.activeAskIDByPane[claudePane.id] != nil
                    && coordinator.askCoordinator.activeAsksByID[coordinator.askCoordinator.activeAskIDByPane[claudePane.id]!]?.cardMessageID != nil
            }
            let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])
            let cardMsgID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)

            let callbackResponse = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
                eventID: "evt-ask-quick-1",
                openMessageID: cardMsgID,
                openChatID: binding.chatID ?? "",
                operatorOpenID: "ou_owner_ask",
                value: ["op": "ask_quick", "ask_id": askID, "opt_index": "1"]
            )))
            XCTAssertNotNil(callbackResponse)
            try await waitUntil { deliveredKeys == ["down", "enter"] }
            XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])

            // Follow-up PostToolUse for the same callID must NOT patch the card to "Answered in Terminal".
            let patchesBeforePost = mockMessaging.patchedCards.count
            coordinator.handleIncomingAskClose(
                paneID: claudePane.id,
                agent: "claude",
                callID: "call-claude-feishu-first",
                failed: false,
                summary: "Release"
            )
            XCTAssertEqual(mockMessaging.patchedCards.count, patchesBeforePost)
        }

        // 3. Terminal answers first (agy PostToolUse) -> Feishu card auto-patches to "Answered in Terminal".
        do {
            let beforePatchCount = mockMessaging.patchedCards.count
            coordinator.handleIncomingAskOpen(
                paneID: claudePane.id,
                agent: "agy",
                hookEventName: "PreToolUse",
                callID: "call-agy-terminal-first",
                questions: question
            )
            try await waitUntil {
                if let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] {
                    return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
                }
                return false
            }
            coordinator.handleIncomingAskClose(
                paneID: claudePane.id,
                agent: "agy",
                callID: "call-agy-terminal-first",
                failed: false,
                summary: nil
            )
            try await waitUntil {
                coordinator.askCoordinator.activeAskIDByPane[claudePane.id] == nil
                    && mockMessaging.patchedCards.count > beforePatchCount
            }
            let latestPatched = try XCTUnwrap(String(data: mockMessaging.patchedCards.last!.data, encoding: .utf8))
            XCTAssertTrue(latestPatched.contains("Answered in Terminal"), latestPatched)
        }

        // 4. Terminal cancels (PostToolUse with failed: true) -> Feishu card auto-patches to "Cancelled".
        do {
            let beforePatchCount = mockMessaging.patchedCards.count
            coordinator.handleIncomingAskOpen(
                paneID: claudePane.id,
                agent: "agy",
                hookEventName: "PreToolUse",
                callID: "call-agy-cancel",
                questions: question
            )
            try await waitUntil {
                if let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] {
                    return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
                }
                return false
            }
            coordinator.handleIncomingAskClose(
                paneID: claudePane.id,
                agent: "agy",
                callID: "call-agy-cancel",
                failed: true,
                summary: nil
            )
            try await waitUntil {
                coordinator.askCoordinator.activeAskIDByPane[claudePane.id] == nil
                    && mockMessaging.patchedCards.count > beforePatchCount
            }
            let latestPatched = try XCTUnwrap(String(data: mockMessaging.patchedCards.last!.data, encoding: .utf8))
            XCTAssertTrue(latestPatched.contains("Cancelled"), latestPatched)
        }

        // 5. Direct text reply to Ask card settles the ask AND drives custom-text picker keys (Down×2 + text).
        do {
            deliveredKeys.removeAll()
            deliveredTexts.removeAll()
            coordinator.handleIncomingAskOpen(
                paneID: claudePane.id,
                agent: "claude",
                hookEventName: "PreToolUse",
                callID: "call-claude-text-reply",
                questions: question
            )
            try await waitUntil {
                if let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] {
                    return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
                }
                return false
            }
            let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])
            let cardMsgID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)

            _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
                eventID: "evt-ask-text-1",
                messageID: "om_user_reply_1",
                rootID: binding.rootMessageID,
                parentID: cardMsgID,
                chatID: binding.chatID ?? "",
                chatType: "p2p",
                senderOpenID: "ou_owner_ask",
                text: "Build Profile target instead",
                mentions: []
            )))
            try await waitUntil {
                deliveredKeys == ["down", "down"] && deliveredTexts.count == 1
            }
            XCTAssertEqual(deliveredTexts.first?.0, "Build Profile target instead")
            XCTAssertEqual(deliveredTexts.first?.1, true)
        }

        // 6. Stop hook fallback clears an orphaned ask if PostToolUse was missed.
        do {
            let beforePatchCount = mockMessaging.patchedCards.count
            coordinator.handleIncomingAskOpen(
                paneID: claudePane.id,
                agent: "claude",
                hookEventName: "PreToolUse",
                callID: "call-orphan",
                questions: question
            )
            try await waitUntil {
                if let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] {
                    return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
                }
                return false
            }
            _ = coordinator.handleAgentHook(paneID: claudePane.id, agent: "claude", event: "stop")
            try await waitUntil {
                coordinator.askCoordinator.activeAskIDByPane[claudePane.id] == nil
                    && mockMessaging.patchedCards.count > beforePatchCount
            }
        }
    }

    @MainActor
    func testCodexRolloutAskPostsCardAnswersViaTUIKeystrokesAndSyncsLocalTerminalAnswer() async throws {
        let suiteName = "fugue.tests.ask.codex.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let codexPane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("codex")))
        codexPane.title = "codex"
        try await waitForProcess(in: codexPane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        coordinator.askCoordinator.keystrokeDelaySeconds = 0
        coordinator.askCoordinator.interQuestionDelaySeconds = 0
        coordinator.askCoordinator.screenPollIntervalSeconds = 0
        coordinator.askCoordinator.sleepProvider = { _ in }

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_codex_ask"
        prefs.appSecret = "sec_codex_ask"
        prefs.targetID = "ou_owner_codex"
        prefs.ownerOpenID = "ou_owner_codex"
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)

        var deliveredKeys: [String] = []
        var deliveredTexts: [(String, Bool)] = []
        coordinator.keyDeliveryObserver = { _, key in deliveredKeys.append(key) }
        coordinator.textDeliveryObserver = { _, text, submit in deliveredTexts.append((text, submit)) }

        let codexArgs = #"{"questions":[{"id":"mode","question":"Choose mode","options":[{"label":"Fast"},{"label":"Thorough"}]},{"id":"note","question":"Extra note","options":null}]}"#
        var currentPending: AgentPendingUserInput? = AgentPendingUserInput(callID: "call_tui_1", argumentsJSON: codexArgs)
        coordinator.terminalCaptureProvider = { _ in "› refactor\nChoose mode" }
        coordinator.transcriptExtractorProvider = { _ in
            let transcript = FeishuTrackATranscript(
                userPrompt: "refactor",
                assistantMarkdown: nil,
                turnState: .streaming,
                pendingUserInput: currentPending
            )
            return (transcript, Date())
        }

        // First sync binds the Codex pane and emits the Ask card once.
        _ = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: codexPane.id))
        try await waitUntil {
            if let id = coordinator.askCoordinator.activeAskIDByPane[codexPane.id] {
                return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
            }
            return false
        }
        let cardCountAfterFirst = mockMessaging.repliedCards.count

        // Repeat sync with the same call_id must NOT duplicate the Ask card.
        _ = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: false)
        XCTAssertEqual(mockMessaging.repliedCards.count, cardCountAfterFirst)

        // Submit multi-question form in Feishu -> drives Codex TUI keystrokes cleanly.
        let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[codexPane.id])
        let cardMsgID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt-codex-submit-1",
            openMessageID: cardMsgID,
            openChatID: binding.chatID ?? "",
            operatorOpenID: "ou_owner_codex",
            value: ["op": "ask_submit", "ask_id": askID],
            formValue: ["pick_0": "1", "custom_1": "Keep tests green"]
        )))
        try await waitUntil {
            deliveredKeys == ["down", "enter"] && deliveredTexts.count == 1
        }
        XCTAssertEqual(deliveredTexts.first?.0, "Keep tests green")
        XCTAssertEqual(deliveredTexts.first?.1, true)

        // Second Codex question answered directly in the local Fugue terminal -> Feishu card auto-syncs!
        let beforeLocalPatch = mockMessaging.patchedCards.count
        currentPending = AgentPendingUserInput(callID: "call_tui_2", argumentsJSON: codexArgs)
        _ = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: false)
        try await waitUntil {
            if let id = coordinator.askCoordinator.activeAskIDByPane[codexPane.id] {
                return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
            }
            return false
        }
        currentPending = nil
        _ = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: false)
        try await waitUntil {
            coordinator.askCoordinator.activeAskIDByPane[codexPane.id] == nil
                && mockMessaging.patchedCards.count > beforeLocalPatch
        }
        let syncedCard = try XCTUnwrap(String(data: mockMessaging.patchedCards.last!.data, encoding: .utf8))
        XCTAssertTrue(syncedCard.contains("Answered in Terminal"), syncedCard)
    }

    @MainActor
    func testResolvedAgentProgramNameFallsBackFromShellWrapperToCodexStatusOrBinding() throws {
        let suiteName = "fugue.tests.ask.codex-wrapper.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: nil))

        // Shell wrapper leaves pane.programName as shell ("zsh"/"bash"), while OSC status reports codex.
        pane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "codex", message: "")
        XCTAssertEqual(FeishuBridgeSyncEngine.resolvedAgentProgramName(for: pane, existingAgentName: nil), "codex")

        // Without status, existing binding agentName still recovers codex.
        pane.statuses = [:]
        XCTAssertEqual(FeishuBridgeSyncEngine.resolvedAgentProgramName(for: pane, existingAgentName: "Codex"), "codex")

        // Codex 0.172+ app-server thread with originator "codex-tui" and source "vscode" matches TUI.
        let candidate = CodexDaemonThreadCandidate(
            threadID: "01a23e97-9f5f-7ec3-93ef-d7d6a1302aaa",
            cwd: "/Users/developer/Documents/projects/Fugue",
            rolloutPath: "/tmp/rollout.jsonl",
            originator: "codex-tui",
            source: "vscode",
            createdAt: 1_796_346_453,
            updatedAt: 1_796_346_500,
            lockTimestamp: 1_796_346_453,
            archived: false,
            verifiedHeldByDaemon: true
        )
        let selected = CodexTitleResolver.selectDaemonThreadCandidate(
            candidates: [candidate],
            tuiCWD: "/Users/developer/Documents/projects/Fugue",
            tuiStartTime: 1_796_346_453
        )
        XCTAssertEqual(selected?.threadID, candidate.threadID)
    }

    // MARK: - Ordering, Repost Suppression & Close-During-Flush Guards

    /// Reproduces the live `nb3-eval-lark-doc` bug where an `agy` `PreToolUse` Ask Card was posted
    /// before the sync engine detected `.blocked`, and 3.5s later `repostFinishedTurnCard` recalled
    /// the prior streaming card and reposted a huge card below the Ask Card (burying it above the
    /// viewport and consuming `pendingCompletionNotifyOpenID`).
    @MainActor
    func testHookAskFlushesPreQuestionCardFirstSuppressesBlockedRepostAndAlertsOnFinalCompletion() async throws {
        let suiteName = "fugue.tests.ask.ordering.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let agyPane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("agy")))
        agyPane.title = "agy"
        try await waitForProcess(in: agyPane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 60

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_agy_order"
        prefs.appSecret = "sec_agy_order"
        prefs.targetID = "ou_owner_order"
        prefs.ownerOpenID = "ou_owner_order"
        prefs.allowInboundControl = true
        prefs.repostFinishedTurnCards = true
        coordinator.setPreferences(prefs)

        var screenText = "Antigravity ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, turnState: .streaming), Date())
        }

        _ = try await coordinator.syncPaneInternal(pane: agyPane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: agyPane.id))

        // Start a turn from Feishu (arms pendingCompletionNotifyOpenID).
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-agy-turn",
            messageID: "om_agy_prompt",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_agy",
            chatType: "p2p",
            senderOpenID: "ou_owner_order",
            text: "Publish to ByteTech"
        )))

        // Agent emits pre-question context that has NOT been flushed to Feishu yet when PreToolUse fires.
        screenText = "Antigravity ready\n> Publish to ByteTech\n\n  Pre-question context: please confirm 2 items below.\n"
        let questions = [
            AgentAskQuestion(
                id: "q0",
                prompt: "Open org link sharing?",
                options: [
                    AgentAskOption(key: "1", label: "(Recommended) Yes"),
                    AgentAskOption(key: "2", label: "No"),
                ]
            ),
            AgentAskQuestion(
                id: "q1",
                prompt: "Select AI declaration",
                options: [
                    AgentAskOption(key: "1", label: "(Recommended) AI assisted"),
                    AgentAskOption(key: "2", label: "Human only"),
                ]
            ),
        ]

        coordinator.handleIncomingAskOpen(
            paneID: agyPane.id,
            agent: "agy",
            hookEventName: "PreToolUse",
            callID: "call-agy-order-1",
            questions: questions
        )

        try await waitUntil {
            guard let askID = coordinator.askCoordinator.activeAskIDByPane[agyPane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID != nil
        }

        let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[agyPane.id])
        let askCardID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)

        // 1. Pre-question streaming content must have been flushed BEFORE the Ask Card landed,
        // and the Ask Card must be the very last message with unquoted <at id=...>.
        let lastSent = try XCTUnwrap(mockMessaging.repliedCards.last)
        XCTAssertEqual(lastSent.id, askCardID, "Ask Card must land strictly last below the pre-question card")
        let askCardText = String(decoding: lastSent.data, as: UTF8.self)
        XCTAssertTrue(askCardText.contains("<at id=ou_owner_order></at>"))
        XCTAssertFalse(askCardText.contains("<at id=\\\"ou_owner_order\\\"></at>"))
        let preQuestionFlushed = mockMessaging.repliedCards.dropLast().contains {
            String(decoding: $0.data, as: UTF8.self).contains("Pre-question context")
        } || mockMessaging.patchedCards.contains {
            String(decoding: $0.data, as: UTF8.self).contains("Pre-question context")
        }
        XCTAssertTrue(preQuestionFlushed, "Pre-question context must flush before the Ask Card is posted")

        // 2. Pane transitions to `.blocked` (OSC 7501 waiting for input): syncEngine MUST NOT repost
        // the streaming card below the Ask Card or consume `pendingCompletionNotifyOpenID`.
        agyPane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "agy", message: "waiting")
        let rawBlockedBinding = try await coordinator.syncPaneInternal(pane: agyPane, in: model, force: true, allowCreateTopic: false)
        let blockedBinding = try XCTUnwrap(rawBlockedBinding)
        XCTAssertEqual(blockedBinding.activityState, .blocked)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Must not recall/repost streaming card while Ask Card is active")
        XCTAssertEqual(mockMessaging.repliedCards.last?.id, askCardID, "Ask Card must remain the bottom-most message during .blocked")
        XCTAssertEqual(blockedBinding.pendingCompletionNotifyOpenID, "ou_owner_order", "Completion tracking must stay armed across the Ask pause")

        // 3. User answers in terminal -> PostToolUse settles the Ask Card, agent resumes and finishes.
        let streamingIDBeforeFinish = blockedBinding.streamingMessageID
        coordinator.handleIncomingAskClose(
            paneID: agyPane.id,
            agent: "agy",
            callID: "call-agy-order-1",
            failed: false,
            summary: nil
        )
        try await waitUntil {
            coordinator.askCoordinator.activeAskIDByPane[agyPane.id] == nil
                && mockMessaging.patchedCards.contains {
                    $0.messageID == askCardID && String(decoding: $0.data, as: UTF8.self).contains("Answered in Terminal")
                }
        }

        agyPane.statuses[""] = ProgramStatus(id: "", state: 1, kind: 0, progress: -1, app: "agy", message: "working")
        screenText += "\n  Published successfully to ByteTech.\n"
        _ = try await coordinator.syncPaneInternal(pane: agyPane, in: model, force: true, allowCreateTopic: false)

        agyPane.statuses[""] = ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "agy", message: "done")
        XCTAssertTrue(coordinator.handleAgentHook(paneID: agyPane.id, agent: "agy", event: "Stop"))
        let rawDoneBinding = try await coordinator.syncPaneInternal(pane: agyPane, in: model, force: true, allowCreateTopic: false)
        let doneBinding = try XCTUnwrap(rawDoneBinding)

        XCTAssertNil(doneBinding.pendingCompletionNotifyOpenID)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.contains(streamingIDBeforeFinish), "Final turn completion must repost once the Ask is settled")
        let finalCard = try XCTUnwrap(mockMessaging.repliedCards.last)
        XCTAssertNotEqual(finalCard.id, askCardID)
        let finalText = String(decoding: finalCard.data, as: UTF8.self)
        XCTAssertTrue(finalText.contains("Published successfully to ByteTech."))
        XCTAssertTrue(finalText.contains("<at id=ou_owner_order></at>"))
    }

    /// With `repostFinishedTurnCards = false`, an active Ask Card must also prevent duplicate
    /// `@mention` patching on `.blocked` and preserve final completion mention after Feishu answer.
    @MainActor
    func testHookAskWithPatchInPlacePreservesFinalCompletionMentionAfterFeishuAnswer() async throws {
        let suiteName = "fugue.tests.ask.patch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let claudePane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        claudePane.title = "claude"
        try await waitForProcess(in: claudePane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 60
        coordinator.askCoordinator.keystrokeDelaySeconds = 0
        coordinator.askCoordinator.interQuestionDelaySeconds = 0
        coordinator.askCoordinator.screenPollIntervalSeconds = 0
        coordinator.askCoordinator.sleepProvider = { _ in }

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_ask_patch"
        prefs.appSecret = "sec_ask_patch"
        prefs.targetID = "ou_owner_patch_ask"
        prefs.ownerOpenID = "ou_owner_patch_ask"
        prefs.allowInboundControl = true
        prefs.repostFinishedTurnCards = false
        coordinator.setPreferences(prefs)

        var screenText = "Claude ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (FeishuTrackATranscript(userPrompt: nil, assistantMarkdown: nil, turnState: .streaming), Date())
        }

        _ = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: claudePane.id))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-patch-turn",
            messageID: "om_patch_prompt",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_patch",
            chatType: "p2p",
            senderOpenID: "ou_owner_patch_ask",
            text: "Run deploy"
        )))

        screenText = "Claude ready\n> Run deploy\n\n  Ready to pick target.\n"
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-patch-1",
            questions: [AgentAskQuestion(id: "q0", prompt: "Target?", options: [AgentAskOption(key: "Staging", label: "Staging")])]
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }

        let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])
        let askCardID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)
        claudePane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "claude", message: "waiting")
        let rawBlocked = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: false)
        let blocked = try XCTUnwrap(rawBlocked)
        XCTAssertEqual(blocked.pendingCompletionNotifyOpenID, "ou_owner_patch_ask")
        XCTAssertFalse(
            mockMessaging.patchedCards.contains { $0.messageID == blocked.streamingMessageID && String(decoding: $0.data, as: UTF8.self).contains("<at id=") },
            "Streaming card must not duplicate @mention while Ask Card is active"
        )

        // Answer in Feishu, then finish the turn.
        _ = await coordinator.handleInboundEvent(.cardAction(FeishuInboundCardAction(
            eventID: "evt-patch-ans",
            openMessageID: askCardID,
            openChatID: binding.chatID ?? "",
            operatorOpenID: "ou_owner_patch_ask",
            value: ["op": "ask_quick", "ask_id": askID, "opt_index": "0"]
        )))
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])

        claudePane.statuses[""] = ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "claude", message: "done")
        screenText += "\n  Staging deploy succeeded.\n"
        XCTAssertTrue(coordinator.handleAgentHook(paneID: claudePane.id, agent: "claude", event: "Stop"))
        let rawFinished = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: false)
        let finished = try XCTUnwrap(rawFinished)
        XCTAssertNil(finished.pendingCompletionNotifyOpenID)
        let lastStreamingPatch = try XCTUnwrap(mockMessaging.patchedCards.last { $0.messageID == finished.streamingMessageID })
        let patchText = String(decoding: lastStreamingPatch.data, as: UTF8.self)
        XCTAssertTrue(patchText.contains("Staging deploy succeeded."))
        XCTAssertTrue(patchText.contains("<at id=ou_owner_patch_ask></at>"))
    }

    /// If an ask closes in the terminal while `openAndPostCard` is waiting for an in-flight sync
    /// to finish, no stale/ghost Ask Card may be posted once the lock clears.
    @MainActor
    func testAskClosedWhileWaitingForInFlightSyncDoesNotPostGhostCard() async throws {
        let suiteName = "fugue.tests.ask.ghost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let claudePane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        claudePane.title = "claude"
        try await waitForProcess(in: claudePane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_ask_ghost"
        prefs.appSecret = "sec_ask_ghost"
        prefs.targetID = "ou_owner_ghost"
        prefs.ownerOpenID = "ou_owner_ghost"
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)
        coordinator.terminalCaptureProvider = { _ in "> help\nWorking..." }

        _ = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: true)
        let repliesBefore = mockMessaging.repliedCards.count

        // Hold `inFlightPanes` so `openAndPostCard`'s pre-Ask flush waits.
        coordinator.topicStore.lockPane(claudePane.id, holder: "simulated-in-flight-sync")
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-ghost-1",
            questions: [AgentAskQuestion(id: "q0", prompt: "Ghost check?", options: [AgentAskOption(key: "Yes", label: "Yes")])]
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        // Terminal closes the ask before the in-flight sync releases.
        coordinator.handleIncomingAskClose(
            paneID: claudePane.id,
            agent: "claude",
            callID: "call-ghost-1",
            failed: true,
            summary: nil
        )
        coordinator.topicStore.unlockPane(claudePane.id)
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])
        XCTAssertEqual(mockMessaging.repliedCards.count, repliesBefore, "Must not post a ghost Ask Card after ask_close settled it during wait")
    }

    /// Codex `request_user_input` triggers `openAndPostCard` from inside `syncPaneInternal`; it must
    /// wait cleanly without deadlocking, land after the streaming card, suppress `.blocked` reposts,
    /// and deliver the final reposted answer once the user input clears.
    @MainActor
    func testCodexRolloutAskLandsBelowStreamingCardWithoutRepostingOrDeadlocking() async throws {
        let suiteName = "fugue.tests.ask.codex.order.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let codexPane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("codex")))
        codexPane.title = "codex"
        try await waitForProcess(in: codexPane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 60

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_codex_order"
        prefs.appSecret = "sec_codex_order"
        prefs.targetID = "ou_owner_codex_order"
        prefs.ownerOpenID = "ou_owner_codex_order"
        prefs.allowInboundControl = true
        prefs.repostFinishedTurnCards = true
        coordinator.setPreferences(prefs)

        let codexArgs = #"{"questions":[{"id":"mode","question":"Choose mode","options":[{"label":"Fast"},{"label":"Thorough"}]}]}"#
        var currentPending: AgentPendingUserInput? = nil
        var currentTurnState: AgentTranscriptTurnState = .streaming
        var screenText = "Codex ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }
        coordinator.transcriptExtractorProvider = { _ in
            (FeishuTrackATranscript(userPrompt: "refactor", assistantMarkdown: nil, turnState: currentTurnState, pendingUserInput: currentPending), Date())
        }

        _ = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: codexPane.id))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-codex-turn",
            messageID: "om_codex_prompt",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_codex",
            chatType: "p2p",
            senderOpenID: "ou_owner_codex_order",
            text: "refactor"
        )))

        // Codex writes pre-question output and enters `.blocked` with pending `request_user_input`.
        screenText = "Codex ready\n› refactor\n\n  Before refactoring, please confirm mode.\n"
        currentPending = AgentPendingUserInput(callID: "call_codex_order_1", argumentsJSON: codexArgs)
        codexPane.statuses[""] = ProgramStatus(id: "", state: 3, kind: 2, progress: -1, app: "codex", message: "waiting")

        let rawCodexBlocked = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: false)
        let blockedBinding = try XCTUnwrap(rawCodexBlocked)
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[codexPane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }

        let askID = try XCTUnwrap(coordinator.askCoordinator.activeAskIDByPane[codexPane.id])
        let askCardID = try XCTUnwrap(coordinator.askCoordinator.activeAsksByID[askID]?.cardMessageID)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.isEmpty, "Codex .blocked with active Ask must not repost streaming card")
        XCTAssertEqual(mockMessaging.repliedCards.last?.id, askCardID, "Codex Ask Card must land strictly after the streaming card")
        XCTAssertEqual(blockedBinding.pendingCompletionNotifyOpenID, "ou_owner_codex_order")

        // Answer cleared in rollout and turn finishes -> reposts final answer with @mention.
        let streamingBeforeDone = blockedBinding.streamingMessageID
        currentPending = nil
        currentTurnState = .completed
        codexPane.statuses[""] = ProgramStatus(id: "", state: 2, kind: 0, progress: -1, app: "codex", message: "done")
        screenText += "\n  Refactor complete.\n"

        let rawCodexDone = try await coordinator.syncPaneInternal(pane: codexPane, in: model, force: true, allowCreateTopic: false)
        let doneBinding = try XCTUnwrap(rawCodexDone)
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[codexPane.id])
        XCTAssertNil(doneBinding.pendingCompletionNotifyOpenID)
        XCTAssertTrue(mockMessaging.deletedMessageIDs.contains(streamingBeforeDone))
        let finalText = String(decoding: try XCTUnwrap(mockMessaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(finalText.contains("Refactor complete."))
        XCTAssertTrue(finalText.contains("<at id=ou_owner_codex_order></at>"))
    }

    /// T17: Verifies Ask lifecycle edge cases:
    /// 1) Bridge window expiry (> pendingTurnBridgeWindow) while an Ask Card is active does NOT
    ///    consume `pendingCompletionNotifyOpenID`;
    /// 2) A mismatched child agent `Stop` hook does NOT settle the parent pane's active Ask Card;
    /// 3) Disabling `allowInboundControl` clears active asks (including Codex asks) so future
    ///    turns never stay permanently silenced;
    /// 4) `/clear` and `/esc` clear active Ask Cards so they neither silence the next session nor
    ///    hijack subsequent user text messages.
    @MainActor
    func testAskLifecycleSurvivesBridgeWindowAndClearsOnDisableInboundClearEscAndIgnoresMismatchedStop() async throws {
        let suiteName = "fugue.tests.ask.lifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let claudePane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        claudePane.title = "claude"
        try await waitForProcess(in: claudePane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.idleCompletionSettleInterval = 60
        coordinator.syncEngine.pendingTurnBridgeWindow = 0.02

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_ask_life"
        prefs.appSecret = "sec_ask_life"
        prefs.targetID = "ou_owner_life"
        prefs.ownerOpenID = "ou_owner_life"
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)

        var screenText = "Claude ready\n"
        coordinator.terminalCaptureProvider = { _ in screenText }

        _ = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: claudePane.id))
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-life-1",
            messageID: "om_life_1",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_life",
            chatType: "p2p",
            senderOpenID: "ou_owner_life",
            text: "Start task"
        )))

        // Open an Ask Card and wait past `pendingTurnBridgeWindow` (0.02s) with `.idle` screen.
        let question = [AgentAskQuestion(id: "q0", prompt: "Proceed?", options: [AgentAskOption(key: "Yes", label: "Yes")])]
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-life-1",
            questions: question
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }

        try await Task.sleep(nanoseconds: 40_000_000)
        let rawAfterBridgeWindow = try await coordinator.syncPaneInternal(pane: claudePane, in: model, force: true, allowCreateTopic: false)
        let afterBridgeWindow = try XCTUnwrap(rawAfterBridgeWindow)
        XCTAssertEqual(afterBridgeWindow.pendingCompletionNotifyOpenID, "ou_owner_life", "Bridge window expiry must not drop completion tracking while Ask Card is active")

        // Mismatched child agent Stop hook (e.g. codex subagent inside Claude pane) must NOT close the Claude Ask Card.
        XCTAssertFalse(coordinator.handleAgentHook(paneID: claudePane.id, agent: "codex", event: "stop"))
        XCTAssertNotNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])

        // Disabling `allowInboundControl` must clear active asks so `hasActiveAsk` never stays stuck true.
        var disabledPrefs = prefs
        disabledPrefs.allowInboundControl = false
        coordinator.setPreferences(disabledPrefs)
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id])

        // Re-enable inbound control, open a new Ask Card, then run `/esc` -> must clear active ask.
        coordinator.setPreferences(prefs)
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-life-esc",
            questions: question
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-life-esc",
            messageID: "om_life_esc",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_life",
            chatType: "p2p",
            senderOpenID: "ou_owner_life",
            text: "/esc"
        )))
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id], "/esc must clear any active Ask Card on the pane")

        // Open another Ask Card, then run `/clear` -> must clear active ask so the next session is never hijacked.
        coordinator.handleIncomingAskOpen(
            paneID: claudePane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-life-clear",
            questions: question
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[claudePane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-life-clear",
            messageID: "om_life_clear",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "p2p_life",
            chatType: "p2p",
            senderOpenID: "ou_owner_life",
            text: "/clear"
        )))
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[claudePane.id], "/clear must clear any active Ask Card from the cleared session")
        screenText = "Claude ready\n"
    }

    /// Reproduces the multi-question edge case where the user skips clicking options in the Ask Card
    /// and instead sends a new plain text message in the bound conversation (without directly quoting
    /// the Ask Card). Must consume the message as the Ask answer and drive ALL questions (never fall
    /// through to raw PTY typing that answers only Q1 and stalls Q2..QN), and must normalize embedded
    /// newlines for single-line TUI picker fields across Claude, Agy, and Codex.
    @MainActor
    func testMultiQuestionAskNewTextMessageAnswersAllQuestionsAcrossClaudeAgyAndCodex() async throws {
        let suiteName = "fugue.tests.ask.multi.text.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockMessaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.newTab(cwd: "/tmp", command: .testAgent("claude")))
        pane.title = "claude"
        try await waitForProcess(in: pane)

        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: mockMessaging, modelsProvider: { [model] })
        defer { coordinator.stop() }
        coordinator.askCoordinator.keystrokeDelaySeconds = 0
        coordinator.askCoordinator.interQuestionDelaySeconds = 0
        coordinator.askCoordinator.screenPollIntervalSeconds = 0
        coordinator.askCoordinator.sleepProvider = { _ in }

        var deliveredEvents: [String] = []
        coordinator.topicSharing.keyDeliveryObserver = { _, key in
            deliveredEvents.append("key:\(key)")
        }
        coordinator.topicSharing.textDeliveryObserver = { _, text, submit in
            deliveredEvents.append("text:\(text)|submit:\(submit)")
        }

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_ask_multi"
        prefs.appSecret = "sec_ask_multi"
        prefs.targetID = "ou_owner_multi"
        prefs.ownerOpenID = "ou_owner_multi"
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = .flat
        prefs.groupMentionFree = true
        coordinator.setPreferences(prefs)
        coordinator.terminalCaptureProvider = { _ in "Claude ready\n" }

        let multiQuestions = [
            AgentAskQuestion(
                id: "q0",
                prompt: "Choose DB",
                options: [AgentAskOption(key: "SQLite", label: "SQLite"), AgentAskOption(key: "Postgres", label: "Postgres")]
            ),
            AgentAskQuestion(
                id: "q1",
                prompt: "Choose cache",
                options: [AgentAskOption(key: "Memory", label: "Memory"), AgentAskOption(key: "Redis", label: "Redis"), AgentAskOption(key: "None", label: "None")]
            ),
            AgentAskQuestion(
                id: "q2",
                prompt: "Enable telemetry?",
                options: [AgentAskOption(key: "Yes", label: "Yes"), AgentAskOption(key: "No", label: "No")]
            ),
        ]

        // 1. Flat group: user sends a new top-level multi-line text message (parentID = nil) for a 3-question Claude Ask.
        await coordinator.bindGroupFromTabMenu(chatID: "oc_flat_multi", chatName: "MultiAsk", paneID: pane.id)
        coordinator.handleIncomingAskOpen(
            paneID: pane.id,
            agent: "claude",
            hookEventName: "PreToolUse",
            callID: "call-multi-claude-1",
            questions: multiQuestions
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[pane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }

        let postsBeforeReply = mockMessaging.postedCards.count
        deliveredEvents.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-multi-flat-text",
            messageID: "om_multi_flat_1",
            rootID: nil,
            parentID: nil,
            chatID: "oc_flat_multi",
            chatType: "group",
            senderOpenID: "ou_owner_multi",
            text: "1. Postgres\n2. Redis\n3. No telemetry",
            mentions: []
        )))

        // Ask must be settled immediately, with NO spurious "Working..." card posted as a normal prompt.
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[pane.id], "Multi-question Ask must consume a new text message in a bound flat group")
        XCTAssertEqual(mockMessaging.postedCards.count, postsBeforeReply, "Consumed Ask reply must not post a normal prompt streaming card")

        let expectedSingleLine = "1. Postgres ; 2. Redis ; 3. No telemetry"
        let expectedClaudeEvents = [
            "key:down", "key:down", "text:\(expectedSingleLine)|submit:true",
            "key:down", "key:down", "key:down", "text:\(expectedSingleLine)|submit:true",
            "key:down", "key:down", "text:\(expectedSingleLine)|submit:true",
            "key:enter",
        ]
        try await waitUntil { deliveredEvents == expectedClaudeEvents }
        XCTAssertEqual(deliveredEvents, expectedClaudeEvents)

        // Drain the deferred Enter callbacks scheduled by `deliverText(submit: true)` before part 2.
        try await Task.sleep(nanoseconds: UInt64((FeishuBridgeTopicSharing.submitEnterDelay + 0.06) * 1_000_000_000))

        // 2. Topic thread (parentID == rootMessageID, NOT askCardID) for a 2-question Agy Ask.
        let agyTwoQuestions = Array(multiQuestions.prefix(2))
        let binding = try XCTUnwrap(coordinator.topicStore.binding(for: pane.id))
        coordinator.handleIncomingAskOpen(
            paneID: pane.id,
            agent: "agy",
            hookEventName: "PreToolUse",
            callID: "call-multi-agy-1",
            questions: agyTwoQuestions
        )
        try await waitUntil {
            guard let id = coordinator.askCoordinator.activeAskIDByPane[pane.id] else { return false }
            return coordinator.askCoordinator.activeAsksByID[id]?.cardMessageID != nil
        }
        deliveredEvents.removeAll()
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt-multi-topic-text",
            messageID: "om_multi_topic_1",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_flat_multi",
            chatType: "group",
            senderOpenID: "ou_owner_multi",
            text: "Use Postgres and Redis",
            mentions: []
        )))
        XCTAssertNil(coordinator.askCoordinator.activeAskIDByPane[pane.id], "Multi-question Ask must consume a topic-level text reply")
        let expectedAgyEvents = [
            "key:down", "key:down", "key:enter", "text:Use Postgres and Redis|submit:true",
            "key:down", "key:down", "key:down", "key:enter", "text:Use Postgres and Redis|submit:true",
        ]
        try await waitUntil { deliveredEvents == expectedAgyEvents }
        XCTAssertEqual(deliveredEvents, expectedAgyEvents)

        // 3. Codex 2-question freeform reply also sanitizes newlines and drives all questions.
        let codexActions = FeishuBridgeAskCoordinator.computePickerActions(
            kind: .codex,
            questions: agyTwoQuestions,
            answer: AgentAskAnswer(
                kind: .answered,
                answersByQuestion: [[], []],
                customAnswers: [nil, nil],
                freeformReply: "Line 1\nLine 2"
            )
        )
        XCTAssertEqual(codexActions, [
            .key("down"), .key("down"), .text("Line 1 ; Line 2", submit: true),
            .key("down"), .key("down"), .key("down"), .text("Line 1 ; Line 2", submit: true),
        ])
    }

    // MARK: - Test Wait Helper

    @MainActor
    private func waitUntil(timeoutSeconds: TimeInterval = 2.5, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for async ask condition")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
