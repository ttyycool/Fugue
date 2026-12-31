import FugueCodingAgents
import SQLite3
import XCTest
@testable import Fugue

final class FeishuOutputClassifierTests: XCTestCase {
    func testClassifiesAntigravityTerminalTurnSeparatesThinkingTimingToolBatchesPromptsAndNoise() throws {
        let capture = """
        ~ ✔ agy --dangerously-skip-permissions

              ▄▀▀▄        Antigravity CLI 1.5.6
             ▀▀▀▀▀▀       user@example.com (Google AI Ultra)
            ▀▀▀▀▀▀▀▀      Gemini 4 Carbon (High)

        › 查一下 Feishu 卡片为啥发这么多通知

        ∴ Thought for 6s  (Gemini 4 Carbon, 1,240 tokens)
          Analyzing FeishuDualTrackExtractor and terminal segmentation rules.
        (ctrl+o to expand)

        ● Read(Sources/Fugue/FeishuDualTrackExtractor.swift)
          ⎿  Read 120 lines
        ● Search(Sources/Fugue)
          ⎿  Found 12 matches
        ● Ran swift test --filter FeishuBridgeTests
          ⎿  Passed 34 tests

        ● 问题已经定位到了：
          - 工具调用和正文交替时会拆成多张卡；
          - `Thought for 6s` 目前没有过滤，也会一起发出去。

          ```swift
          // Thought for 99s and ● Read(inside_fence) must stay narrative
          let keepCodeFence = true
          ```

        Worked for 14s • 7:52 PM

        ────────────────────────────────────────
        > Ask Antigravity CLI to do anything
        ────────────────────────────────────────
        ? for shortcuts                     Gemini 4 Carbon · high
        """

        let result = FeishuOutputClassifier.classifyTerminalOutput(capture)

        XCTAssertEqual(result.metricsByCategory[.startupBanner]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.userPrompt]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.thinking]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.timingMeta]?.blockCount, 2)
        XCTAssertEqual(result.metricsByCategory[.toolCall]?.blockCount, 3)
        XCTAssertEqual(result.toolBatchCount, 1, "All 3 consecutive tool calls must coalesce into 1 toolBatch")

        let narrativeText = result.blocks
            .filter { $0.category == .narrative }
            .map(\.text)
            .joined(separator: "\n")
        XCTAssertTrue(narrativeText.contains("问题已经定位到了"))
        XCTAssertTrue(narrativeText.contains("Thought for 99s"))
        XCTAssertFalse(narrativeText.contains("∴ Thought for 6s"))
        XCTAssertFalse(narrativeText.contains("Analyzing FeishuDualTrackExtractor"))
        XCTAssertFalse(narrativeText.contains("ctrl+o to expand"))
        XCTAssertFalse(narrativeText.contains("Worked for 14s"))

        let toolBatch = result.coalescedItems.first {
            if case .toolBatch = $0 { return true }
            return false
        }
        guard case .toolBatch(let tools, _, let foldedTitle) = toolBatch else {
            return XCTFail("Expected a coalesced toolBatch")
        }
        XCTAssertEqual(tools.map(\.name), ["Read", "Search", "Ran"])
        XCTAssertEqual(foldedTitle, "🔧 工具调用 ×3（Read, Search, Ran）")

        let chromeText = result.blocks
            .filter { $0.category == .chromeNoise }
            .map(\.text)
            .joined(separator: "\n")
        XCTAssertTrue(chromeText.contains("? for shortcuts"))
        XCTAssertTrue(chromeText.contains("Ask Antigravity CLI to do anything"))
    }

    func testClassifiesInteractiveApprovalPromptWithoutHidingOrFoldingIntoTools() {
        let capture = """
        ● Edit(Sources/Fugue/FeishuOutputClassifier.swift)
          ⎿  Updated 10 lines

        Do you want to make this edit to FeishuOutputClassifier.swift?
          ❯ 1. Yes
            2. No (esc)
        """

        let result = FeishuOutputClassifier.classifyTerminalOutput(capture)
        XCTAssertEqual(result.metricsByCategory[.toolCall]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.interactivePrompt]?.blockCount, 1)

        let promptBlock = result.blocks.first { $0.category == .interactivePrompt }
        XCTAssertTrue(promptBlock?.text.contains("Do you want to make this edit") == true)
        XCTAssertTrue(promptBlock?.text.contains("❯ 1. Yes") == true)
    }

    func testClassifiesAntigravityHistoricalTranscriptJSONLAndCoalescesToolBursts() {
        let sampleJSONL = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\n帮我看下构建为什么慢\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"Need to inspect Package.swift and recent logs first.","tool_calls":[{"name":"read_file","args":{"Path":"/repo/Package.swift"}},{"name":"read_file","args":{"Path":"/repo/Sources/Fugue/main.swift"}},{"name":"run_command","args":{"CommandLine":"swift build --verbose"}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"package contents..."}"#,
            #"{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","content":"main contents..."}"#,
            #"{"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Build complete!"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"Now summarize the two bottlenecks.","content":"主要有两个瓶颈：\n1. 本地缓存未命中\n2. 串行编译"}"#,
            #"{"step_index":6,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","content":"checkpoint saved"}"#
        ].joined(separator: "\n")

        let result = AntigravityAgentAdapter.classifyTranscriptJSONL(sampleJSONL)
        XCTAssertEqual(result.metricsByCategory[.userPrompt]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.thinking]?.blockCount, 2)
        XCTAssertEqual(result.metricsByCategory[.toolCall]?.blockCount, 3)
        XCTAssertEqual(result.metricsByCategory[.narrative]?.blockCount, 1)
        XCTAssertEqual(result.metricsByCategory[.chromeNoise]?.blockCount, 1)
        XCTAssertEqual(result.toolBatchCount, 1)

        let batch = result.coalescedItems.first {
            if case .toolBatch = $0 { return true }
            return false
        }
        if case .toolBatch(let tools, _, let foldedTitle) = batch {
            XCTAssertEqual(tools.count, 3)
            XCTAssertEqual(foldedTitle, "🔧 工具调用 ×3（read_file ×2, run_command）")
        } else {
            XCTFail("Expected 3 consecutive tool calls to coalesce into one toolBatch")
        }

        // When interleaved with a second thinking+tool cycle, hiding thinking+chromeNoise merges all tools between narratives
        let interleavedJSONL = [
            #"{"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"Step 1","tool_calls":[{"name":"read_file","args":{"Path":"/repo/A.swift"}}]}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"Step 2","tool_calls":[{"name":"edit_file","args":{"Path":"/repo/A.swift"}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"已完成修改。"}"#
        ].joined(separator: "\n")
        let interleavedResult = AntigravityAgentAdapter.classifyTranscriptJSONL(interleavedJSONL)
        XCTAssertEqual(interleavedResult.toolBatchCount, 2)
        let mergedHidden = interleavedResult.coalescedItems(hiding: [.thinking, .timingMeta, .chromeNoise])
        XCTAssertEqual(mergedHidden.count, 2, "Hidden thinking merges both tool steps into 1 toolBatch + 1 narrative")
        if case .toolBatch(let tools, _, let title) = mergedHidden[0] {
            XCTAssertEqual(tools.map(\.name), ["read_file", "edit_file"])
            XCTAssertEqual(title, "🔧 工具调用 ×2（read_file, edit_file）")
        } else {
            XCTFail("Expected merged toolBatch at index 0")
        }
    }

    func testSegmentForFeishuCardsSplitsNearBudgetWithZeroLostCharacters() throws {
        var lines: [String] = [
            "› 执行超长重构验证任务",
            "● Read(Package.swift)",
            "  ⎿  Read 40 lines"
        ]
        var expectedTokens: [String] = []
        for idx in 1...60 {
            let token = String(format: "TOKEN_%03d_KEEP_ALL_CONTENT_VERBATIM", idx)
            expectedTokens.append(token)
            lines.append("Line \(idx): \(token) — structured diagnostic detail for overflow pagination.")
        }

        let slices = FeishuOutputClassifier.segmentForFeishuCards(lines: lines, maxCharacters: 900)
        XCTAssertGreaterThanOrEqual(slices.count, 3, "Turn exceeding card budget must split across multiple cards")
        for (idx, slice) in slices.enumerated() where idx > 0 {
            XCTAssertGreaterThanOrEqual(slice.startLine, slices[idx - 1].endLine, "Slice line ranges must remain monotonic for prefix compaction")
        }

        let combined = slices.map(\.text).joined(separator: "\n")
        XCTAssertTrue(combined.contains("Read(Package.swift)"))
        for token in expectedTokens {
            XCTAssertTrue(combined.contains(token), "Zero character loss required: missing \(token)")
        }
    }

    private func visibleKinds(of slice: FeishuTerminalOutputSegmenter.SegmentSlice) -> [String] {
        FeishuOutputClassifier.classifyNormalizedLines(slice.text.components(separatedBy: "\n"))
            .coalescedItems(hiding: FeishuOutputClassifier.defaultFeishuHiddenCategories)
            .map { item in
                switch item {
                case .block(let block): return "\(block.category)"
                case .toolBatch: return "tools"
                }
            }
    }

    func testCollapsedToolCallsDoNotFillACardOnTheirOwn() throws {
        // A turn with many tool calls: they fold into one panel, so they must not use up the
        // visible budget and push the reply (or themselves) onto a card of their own.
        for (toolCount, replyLength) in [(60, 30), (120, 30), (40, 1_500)] {
            var screen = AgentVirtualScreenBuilder()
            screen.appendPrompt("看一下这个问题")
            screen.appendReply("我先看看相关代码。")
            for idx in 0..<toolCount {
                screen.appendTool(name: "Read", detail: "Sources/Fugue/FeishuBridgeCoordinator\(idx).swift")
            }
            screen.appendReply(String(repeating: "结论文字。", count: replyLength / 5))

            let slices = FeishuOutputClassifier.segmentForFeishuCards(lines: screen.lines)
            XCTAssertEqual(slices.count, 1, "\(toolCount) tools: \(slices.map(visibleKinds))")
            XCTAssertEqual(visibleKinds(of: try XCTUnwrap(slices.first)), ["userPrompt", "narrative", "tools", "narrative"])
        }
    }

    private static let agyBanner = [
        "  Antigravity CLI 1.5.10",
        "  user@example.com (Google AI Ultra)",
        "  Orchestrator (Carbon)",
        "  ~/work/demo",
        ""
    ]
    private static let agyRule = String(repeating: "─", count: 100)
    private static let agyStatus = String(repeating: " ", count: 80) + "auto · Orchestrator (Carbon)"

    private func feishuCardText(screen lines: [String]) -> String {
        let clean = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: lines.joined(separator: "\n"))
        return FeishuOutputClassifier.segmentForFeishuCards(lines: clean).map(\.text).joined(separator: "\n")
    }

    func testAgyModelPickerAndSlashTypeaheadNeverReachCards() {
        let conversation = ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let picker = Self.agyBanner + conversation + [
            Self.agyRule, ">", Self.agyRule,
            "Switch Model", "",
            "  Search:", "          " + String(repeating: "─", count: 20), "",
            "  Gemini 4 Carbon", "  Gemini 4 Argon",
            "> Orchestrator          (current)",
            "  Claude Opus 5.5", "",
            "  Planner   [Carbon]   Argon", "",
            "Keyboard: ↑/↓ Navigate  ←/→/tab Planner  enter Select  esc Go Back", "",
            Self.agyStatus
        ]
        let typeahead = Self.agyBanner + conversation + [
            Self.agyRule, "> /model", Self.agyRule,
            "> /model              Set a model, or run a single prompt on another model",
            "  /add-dir            Add a directory to the workspace",
            "   ↓ 50 more",
            "  ↑/↓ Navigate · enter Select · tab Complete",
            "esc to cancel" + Self.agyStatus
        ]
        for (name, screen) in [("picker", picker), ("typeahead", typeahead)] {
            let card = feishuCardText(screen: screen)
            XCTAssertTrue(card.contains("这是一个演示项目。"), "\(name): \(card)")
            for noise in ["Switch Model", "Gemini 4 Argon", "Orchestrator          (current)", "Keyboard:", "Navigate",
                          "Set a model", "50 more", "auto · Orchestrator"] {
                XCTAssertFalse(card.contains(noise), "\(name) leaked \(noise): \(card)")
            }
        }
    }

    func testAgySlashCommandPanelsUnderTheComposerNeverReachCards() {
        let conversation = ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let promo = [" ┃ Introducing a new model", " ┃ esc to dismiss"]
        let panels: [(String, [String])] = [
            // /resume: two stacked hint rows, and a promo box directly above the composer (its
            // removal takes the composer's top rule with it).
            ("resume", promo + [Self.agyRule, ">", Self.agyRule,
                                "  Conversations",
                                "> Building Always-On Agents Article        demo    3398 steps",
                                "  [1-10 of 131 items]",
                                "Keyboard: ↑/↓ Navigate  ←/→ Page  enter Select  f2 Rename  tab Switch",
                                "  esc Go back / Clear search", Self.agyStatus]),
            ("context", [Self.agyRule, ">", Self.agyRule,
                         "└ Context Usage", "  System prompt   4.1k", "  Messages        12k",
                         "  ↑/↓ Scroll · pgup/pgdown Page · ctrl+end Bottom · ctrl+home Top · esc Close", Self.agyStatus]),
            ("hooks", [Self.agyRule, ">", Self.agyRule,
                       " Hooks", "   5 hook types", " > PreToolUse      Before tool execution  1 hook",
                       "   ↑/↓ Navigate · enter Select", Self.agyStatus])
        ]
        for (name, panel) in panels {
            let card = feishuCardText(screen: Self.agyBanner + conversation + panel)
            XCTAssertTrue(card.contains("这是一个演示项目。"), "\(name): \(card)")
            for noise in ["Conversations", "3398 steps", "Keyboard:", "Clear search", "Context Usage", "pgup/pgdown",
                          "hook types", "PreToolUse", "Navigate", "auto · Orchestrator"] {
                XCTAssertFalse(card.contains(noise), "\(name) leaked \(noise): \(card)")
            }
        }

        // A typeahead a full redraw left in the middle of the capture goes too, and what follows stays.
        let redrawn = Self.agyBanner + [
            Self.agyRule, "> /diff", Self.agyRule,
            "> /diff  View uncommitted changes and per-turn diffs", "",
            "  ↑/↓ Navigate · enter Select · tab Complete",
            "esc to cancel" + Self.agyStatus, ""
        ] + conversation + [Self.agyRule, ">", Self.agyRule, "? for shortcuts" + Self.agyStatus]
        let card = feishuCardText(screen: redrawn)
        XCTAssertTrue(card.contains("这是一个演示项目。"), card)
        XCTAssertFalse(card.contains("View uncommitted changes"), card)
        XCTAssertFalse(card.contains("tab Complete"), card)
    }

    func testAgyFullScreenPanelIsCutUsingTheViewport() {
        let scrollback = Self.agyBanner + ["> 这个项目是做什么的？", "● 这是一个演示项目。", ""]
        let changelog = [
            "   Antigravity CLI Changelog", "",
            "  ## 1.5.10", "  • Added accept-edits mode to remote sessions.",
            "  (1–56 of 2855 lines)",
            "  ↑/↓ Navigate · esc Cancel", Self.agyStatus
        ]
        let viewport = changelog + Array(repeating: "", count: 3)
        let snapshot = TerminalViewportCursorSnapshot(
            viewportLines: viewport, cursorRow: 0, cursorColumn: 0, cursorVisible: false, isScrolledToBottom: true
        )
        let clean = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: (scrollback + viewport).joined(separator: "\n"),
            viewportSnapshot: snapshot
        )
        XCTAssertTrue(clean.contains("● 这是一个演示项目。"), "\(clean)")
        XCTAssertFalse(clean.contains { $0.contains("Changelog") || $0.contains("accept-edits") || $0.contains("Navigate") }, "\(clean)")

        // The folder-trust question takes the whole viewport too, but it must be answered: it stays.
        let trust = [
            "Accessing workspace:", "~/work/demo", "",
            "Do you trust the contents of this project?",
            "> Yes, I trust this folder", "  No, exit",
            "  ↑/↓ Navigate · enter Confirm", Self.agyStatus
        ]
        let trustClean = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: trust.joined(separator: "\n"),
            viewportSnapshot: TerminalViewportCursorSnapshot(
                viewportLines: trust, cursorRow: 0, cursorColumn: 0, cursorVisible: false, isScrolledToBottom: true
            )
        )
        XCTAssertTrue(trustClean.contains("Do you trust the contents of this project?"), "\(trustClean)")
    }

    func testLocalSlashCommandEchoIsHiddenButSlashCommandTurnsStay() {
        let screen = Self.agyBanner + [
            "> /model",
            "  ⎿  Exited /model command",
            "",
            "> /model",
            "  ⎿  Model set to Orchestrator (Carbon)",
            "",
            "> /review the latest diff",
            "● Bash(git diff)",
            "  ⎿  2 files changed",
            "● The diff looks good.",
            "",
            Self.agyRule, ">", Self.agyRule,
            "? for shortcuts" + Self.agyStatus
        ]
        let card = feishuCardText(screen: screen)
        XCTAssertFalse(card.contains("/model"), card)
        XCTAssertFalse(card.contains("Model set to"), card)
        XCTAssertTrue(card.contains("/review the latest diff"), card)
        XCTAssertTrue(card.contains("The diff looks good."), card)

        // A slash command still waiting for its turn is not hidden either.
        let pending = feishuCardText(screen: Self.agyBanner + ["> /review the latest diff", ""])
        XCTAssertTrue(pending.contains("/review the latest diff"), pending)

        // Panel notes and command output whose prompt was redrawn away or that run on into
        // other output are hidden too.
        let notes = feishuCardText(screen: Self.agyBanner + [
            "> /keybindings", "  ⎿  <output +13 lines>", "       \"edit.yank\": [\"ctrl+y\"],", "     }", "",
            "> 继续", "● 好的。", "",
            "> /artifact", "  ⎿  Exited /artifact command", "",
            "● 还有别的吗？"
        ])
        for noise in ["/artifact", "Exited", "/keybindings", "edit.yank"] {
            XCTAssertFalse(notes.contains(noise), "leaked \(noise): \(notes)")
        }
        XCTAssertTrue(notes.contains("好的。"), notes)
        XCTAssertTrue(notes.contains("还有别的吗？"), notes)
    }

    func testApprovalMenusUnderTheComposerStayVisible() {
        let screen = Self.agyBanner + [
            "● Bash(rm -rf build)",
            Self.agyRule, ">", Self.agyRule,
            "Do you want to run this command?",
            "❯ 1. Yes",
            "  2. No",
            "  ↑/↓ Navigate · enter Select"
        ]
        let clean = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: screen.joined(separator: "\n"))
        let prompts = FeishuOutputClassifier.classifyNormalizedLines(clean).blocks
            .filter { $0.category == .interactivePrompt }
            .flatMap(\.lines)
        XCTAssertTrue(prompts.contains("Do you want to run this command?"), "\(clean)")
        XCTAssertTrue(prompts.contains("❯ 1. Yes"), "\(clean)")
    }

    func testHidesDecoratedThoughtVariantsWhilePreservingProseAndCodeFences() {
        let decoratedThoughts = [
            "Thought for 6s, 772 tokens",
            "▸ Thought for 6s, 772 tokens",
            "▾ Thought for 1m 2s, 772 tokens",
            "💭 Thought (6s, 772 tokens)",
            "✦ Thought for <1s",
            "│ Thought for 6s, 772 tokens",
            "**Thought for 6s, 772 tokens**",
            "[Thought for 6s]",
            "\u{200B}Thought for 6s, 772 tokens"
        ]
        for variant in decoratedThoughts {
            let single = FeishuOutputClassifier.classifyNormalizedLines([variant])
            XCTAssertEqual(single.blocks.first?.category, .thinking, "Variant '\(variant)' must classify as .thinking")
        }

        let lines = decoratedThoughts + [
            "Thought this might help explain the issue.",
            "```swift",
            "// Thought for 99s must stay inside code fences",
            "```"
        ]

        let result = FeishuOutputClassifier.classifyNormalizedLines(lines)
        let visibleItems = result.coalescedItems(hiding: FeishuOutputClassifier.defaultFeishuHiddenCategories)
        let rendered = visibleItems.compactMap { item -> String? in
            if case .block(let block) = item { return block.lines.joined(separator: "\n") }
            return nil
        }.joined(separator: "\n")
        XCTAssertFalse(rendered.contains("772 tokens"))
        XCTAssertFalse(rendered.contains("Thought for <1s"))
        XCTAssertFalse(rendered.contains("[Thought for 6s]"))
        XCTAssertTrue(rendered.contains("Thought this might help explain the issue."))
        XCTAssertTrue(rendered.contains("// Thought for 99s must stay inside code fences"))
    }

    /// Entries shaped like Claude Code 2.1.x `~/.claude/projects/<cwd>/<session>.jsonl`.
    func testClaudeTranscriptRendersPromptsRepliesAndToolsWithoutThinkingOrHarnessMessages() {
        let steps: [[String: Any]] = [
            ["type": "user", "isSidechain": false, "message": ["role": "user", "content": "检查构建"]],
            ["type": "api-request-blob", "message": ["content": [["type": "text", "text": "<system-reminder>huge request</system-reminder>"]]]],
            ["type": "assistant", "isSidechain": false, "message": ["content": [["type": "thinking", "thinking": "SECRET THINKING"]]]],
            ["type": "assistant", "isSidechain": false, "message": ["content": [["type": "text", "text": "I will check the build."]]]],
            ["type": "assistant", "isSidechain": false, "message": ["content": [["type": "tool_use", "name": "Bash", "input": ["command": "swift build"]]]]],
            ["type": "user", "toolUseResult": ["stdout": "ok"], "message": ["content": [["type": "tool_result", "content": "Build complete!"]]]],
            ["type": "user", "message": ["content": "<task-notification>background task done</task-notification>"]],
            ["type": "user", "isMeta": true, "message": ["content": "[Image: original 2160x1920]"]],
            ["type": "user", "isCompactSummary": true, "isVisibleInTranscriptOnly": true, "message": ["content": "This session is being continued from a previous conversation that ran out of context.\nSummary:\n1. Primary Request"]],
            ["type": "user", "message": ["content": [["type": "text", "text": "This session is being continued from a previous conversation that ran out of context."]]]],
            ["type": "assistant", "isSidechain": true, "message": ["content": [["type": "text", "text": "SUBAGENT CHATTER"]]]],
            ["type": "assistant", "isSidechain": false, "message": ["content": [["type": "text", "text": "Build passed."]]]]
        ]
        let screen = CodingAgent.claude.adapter.renderVirtualScreen(steps: steps)
        XCTAssertEqual(screen, [
            "> 检查构建",
            "",
            "  I will check the build.",
            "",
            "● Bash(swift build)",
            "",
            "  Build passed."
        ])
    }

    /// Current Codex logs (`event_msg` `item_completed`) and older ones (`user_message` / `agent_message` /
    /// `response_item` tool calls) render to the same layout.
    func testCodexTranscriptRendersCurrentAndLegacyRolloutFormats() {
        func item(_ item: [String: Any]) -> [String: Any] {
            ["type": "event_msg", "payload": ["type": "item_completed", "item": item]]
        }
        let current: [[String: Any]] = [
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "# AGENTS.md instructions"]]]],
            item(["type": "UserMessage", "content": [["type": "text", "text": "升级 CPA"]]]),
            item(["type": "Reasoning", "summary_text": ["SECRET REASONING"]]),
            item(["type": "AgentMessage", "content": [["type": "Text", "text": "先确认当前版本。"]]]),
            item(["type": "CommandExecution", "command": ["/bin/zsh", "-lc", "systemctl status cpa"]]),
            item(["type": "FileChange", "changes": [["path": "/etc/cpa/config.yaml"]]]),
            item(["type": "Extension", "kind": "web.search", "query": "CLIProxyAPI latest release"]),
            ["type": "event_msg", "payload": ["type": "token_count"]],
            item(["type": "AgentMessage", "content": [["type": "Text", "text": "已升级到 8.0.72。"]]])
        ]
        XCTAssertEqual(CodingAgent.codex.adapter.renderVirtualScreen(steps: current), [
            "> 升级 CPA",
            "",
            "  先确认当前版本。",
            "",
            "● Bash(systemctl status cpa)",
            "● Edit(config.yaml)",
            "● WebSearch(CLIProxyAPI latest release)",
            "",
            "  已升级到 8.0.72。"
        ])

        let legacy: [[String: Any]] = [
            ["type": "event_msg", "payload": ["type": "user_message", "message": "fix the test"]],
            ["type": "response_item", "payload": ["type": "reasoning", "summary": [["text": "SECRET"]]]],
            ["type": "response_item", "payload": ["type": "function_call", "name": "shell", "arguments": #"{"command":["bash","-lc","swift test"]}"#]],
            ["type": "response_item", "payload": ["type": "custom_tool_call", "name": "apply_patch", "input": "*** Begin Patch"]],
            ["type": "event_msg", "payload": ["type": "agent_message", "message": "Fixed."]]
        ]
        XCTAssertEqual(CodingAgent.codex.adapter.renderVirtualScreen(steps: legacy), [
            "> fix the test",
            "",
            "● Bash(swift test)",
            "● Edit(*** Begin Patch)",
            "",
            "  Fixed."
        ])
    }

    /// Claude Code registers each running session as `~/.claude/sessions/<pid>.json`, so the pane's own
    /// process resolves to its exact transcript (never "the newest file in this cwd").
    func testAgentTranscriptLocatorResolvesClaudeSessionFromProcessRegistration() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = "/Users/someone/repos/Fugue"
        let sessionID = "11111111-2222-3333-4444-555555555555"
        let pid = ProcessInfo.processInfo.processIdentifier

        let sessions = home.appendingPathComponent(".claude/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": pid, "sessionId": sessionID, "cwd": cwd, "status": "busy"])
            .write(to: sessions.appendingPathComponent("\(pid).json"))

        let projectDirectory = try XCTUnwrap(ClaudeAgentAdapter.projectDirectories(cwd: cwd, homeDirectory: home).first)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let transcript = projectDirectory.appendingPathComponent("\(sessionID).jsonl")
        try Data().write(to: transcript)
        // A newer, unrelated session in the same cwd must not be picked.
        try Data("{}\n".utf8).write(to: projectDirectory.appendingPathComponent("99999999-other-session.jsonl"))

        let location = AgentRegistry.locateSession(programName: "claude", pid: 1, foregroundGroup: pid, homeDirectory: home)
        XCTAssertEqual(location?.agent, .claude)
        XCTAssertEqual(location?.identityKey, "claude:" + sessionID)
        XCTAssertEqual(location?.url.lastPathComponent, "\(sessionID).jsonl")

        XCTAssertNil(
            AgentRegistry.locateSession(programName: "zsh", pid: 1, foregroundGroup: 0, homeDirectory: home),
            "Without a registered agent process the pane keeps using the screen"
        )
    }

    func testAntigravityTailReaderMergesUserFacingSQLiteErrorStepsWithoutDuplicatingRetries() throws {
        func appendVarint(_ value: UInt64, to data: inout Data) {
            var v = value
            while true {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                data.append(byte)
                if v == 0 { break }
            }
        }
        func appendLengthDelimited(field: Int, payload: Data, to data: inout Data) {
            appendVarint(UInt64((field << 3) | 2), to: &data)
            appendVarint(UInt64(payload.count), to: &data)
            data.append(payload)
        }
        func appendVarintField(field: Int, value: UInt64, to data: inout Data) {
            appendVarint(UInt64((field << 3) | 0), to: &data)
            appendVarint(value, to: &data)
        }
        func makeErrorStepPayload(userMsg: String, shortErr: String, errID: String, showModel: Bool, showUser: Bool) -> Data {
            var detail = Data()
            if !userMsg.isEmpty { appendLengthDelimited(field: 1, payload: Data(userMsg.utf8), to: &detail) }
            if !shortErr.isEmpty { appendLengthDelimited(field: 2, payload: Data(shortErr.utf8), to: &detail) }
            if !errID.isEmpty { appendLengthDelimited(field: 6, payload: Data(errID.utf8), to: &detail) }
            var msg = Data()
            appendLengthDelimited(field: 3, payload: detail, to: &msg)
            if showModel { appendVarintField(field: 4, value: 1, to: &msg) }
            if showUser { appendVarintField(field: 5, value: 1, to: &msg) }
            var top = Data()
            appendVarintField(field: 1, value: 17, to: &top)
            appendLengthDelimited(field: 24, payload: msg, to: &top)
            return top
        }
        func jsonLine(_ object: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-agy-err-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let convID = "f8d0fa4a-0dae-4b76-bb9b-f8ef4c605694"
        let logsDir = root.appendingPathComponent("brain/\(convID)/.system_generated/logs", isDirectory: true)
        let convsDir = root.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convsDir, withIntermediateDirectories: true)

        let jsonlURL = logsDir.appendingPathComponent("transcript_full.jsonl")
        let initialJSONL = [
            try jsonLine(["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\nreview一下这个仓库\n</USER_REQUEST>"]),
            try jsonLine(["step_index": 1, "type": "PLANNER_RESPONSE", "content": "先检查仓库结构。", "tool_calls": []])
        ].joined(separator: "\n") + "\n"
        try initialJSONL.write(to: jsonlURL, atomically: true, encoding: .utf8)

        let dbURL = convsDir.appendingPathComponent("\(convID).db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(
            sqlite3_exec(handle, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL, status INTEGER NOT NULL, step_payload BLOB);", nil, nil, nil),
            SQLITE_OK
        )

        func insertStep(idx: Int, payload: Data) {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(handle, "INSERT INTO steps (idx, step_type, status, step_payload) VALUES (?1, 17, 3, ?2);", -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, sqlite3_int64(idx))
            _ = payload.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(payload.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        // Silent internal retry (showModel=false, showUser=false) must stay hidden.
        insertStep(
            idx: 2,
            payload: makeErrorStepPayload(userMsg: "", shortErr: "API error (attempt 1)", errID: "retry-2", showModel: false, showUser: false)
        )

        let reader = AgentTranscriptTailReader()
        let beforeError = try XCTUnwrap(reader.virtualScreen(at: jsonlURL, agent: .agy))
        XCTAssertFalse(beforeError.joined(separator: "\n").contains("API error (attempt 1)"))

        // User-facing quota error arrives in SQLite without changing transcript_full.jsonl byte size.
        insertStep(
            idx: 3,
            payload: makeErrorStepPayload(
                userMsg: "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h4m15s.",
                shortErr: "RESOURCE_EXHAUSTED (code 429): Individual quota reached.",
                errID: "f8d0fa4a-0dae-4b76-bb9b-f8ef4c605694-7",
                showModel: false,
                showUser: true
            )
        )

        let afterQuotaError = try XCTUnwrap(reader.virtualScreen(at: jsonlURL, agent: .agy))
        XCTAssertTrue(afterQuotaError.contains("  ⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h4m15s."))
        XCTAssertTrue(afterQuotaError.contains("  Error ID: f8d0fa4a-0dae-4b76-bb9b-f8ef4c605694-7"))
        XCTAssertFalse(afterQuotaError.joined(separator: "\n").contains("API error (attempt 1)"))

        // Appending `continue` (step_index 4) keeps the error in Turn 1 before `> continue`.
        let fileHandle = try FileHandle(forWritingTo: jsonlURL)
        try fileHandle.seekToEnd()
        try fileHandle.write(contentsOf: Data((try jsonLine(["step_index": 4, "type": "USER_INPUT", "content": "<USER_REQUEST>\ncontinue\n</USER_REQUEST>"]) + "\n").utf8))
        try fileHandle.close()

        let afterContinue = try XCTUnwrap(reader.virtualScreen(at: jsonlURL, agent: .agy))
        let errIdx = try XCTUnwrap(afterContinue.firstIndex(of: "  Error ID: f8d0fa4a-0dae-4b76-bb9b-f8ef4c605694-7"))
        let contIdx = try XCTUnwrap(afterContinue.firstIndex(of: "> continue"))
        XCTAssertLessThan(errIdx, contIdx)
    }

    func testStripsMultiCommandPreAgentShellHistoryBeforeStartupBanner() throws {
        let capture = """
        .../repos/Features/EditorAPI/ttjs-migaration develop ⇡3 ✔ cd ../../../

        ~/repos ✔ ls
        Games   Features   build-tools-platform
        ~/repos ✔ cd Fugue

        ~/repos/Fugue feat/feishu-turn-completion-mention !? ✔ agy --dangerously-skip-permissions

              ▄▀▀▄        Antigravity CLI 1.5.9
             ▀▀▀▀▀▀       demo.account@example.com (Google AI Ultra)
            ▀▀▀▀▀▀▀▀      Orchestrator (Carbon)
           ▄▀▀    ▀▀▄     ~/repos/Fugue
          ▄▀▀      ▀▀▄

        > 你好
        ● 你好，请问有什么可以帮您？
        """

        let cleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: capture)
        let joinedCleaned = cleaned.joined(separator: "\n")
        XCTAssertFalse(joinedCleaned.contains("cd ../../../"))
        XCTAssertFalse(joinedCleaned.contains("AGame"))
        XCTAssertFalse(joinedCleaned.contains("cd Fugue"))
        XCTAssertFalse(joinedCleaned.contains("agy --dangerously-skip-permissions"))
        XCTAssertEqual(cleaned.first, "Antigravity CLI 1.5.9")

        let slices = FeishuOutputClassifier.segmentForFeishuCards(lines: capture.components(separatedBy: .newlines))
        let allCardText = slices.map(\.text).joined(separator: "\n")
        XCTAssertFalse(allCardText.contains("cd ../../../"))
        XCTAssertFalse(allCardText.contains("AGame"))
        XCTAssertFalse(allCardText.contains("agy --dangerously-skip-permissions"))
        XCTAssertTrue(allCardText.contains("Antigravity CLI 1.5.9"))
        XCTAssertTrue(allCardText.contains("你好，请问有什么可以帮您？"))
    }

    func testTailReaderEnforcesLRUCapEvictionChunkedBurstAndStepReduction() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tail-lru-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writeClaudeFile(_ name: String, prompt: String, reply: String, extraLines: [String] = []) throws -> URL {
            let url = dir.appendingPathComponent(name)
            var rows = [
                #"{"type":"user","message":{"content":"\#(prompt)"}}"#,
                #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"\#(String(repeating: "x", count: 8000))"}]}}"#,
                #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"internal thought"},{"type":"text","text":"\#(reply)"}]}}"#
            ]
            rows.append(contentsOf: extraLines)
            try (rows.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return url
        }

        let reader = AgentTranscriptTailReader(maxCachedSessions: 2)
        let u1 = try writeClaudeFile("s1.jsonl", prompt: "First", reply: "Reply 1")
        let u2 = try writeClaudeFile("s2.jsonl", prompt: "Second", reply: "Reply 2")
        let u3 = try writeClaudeFile("s3.jsonl", prompt: "Third", reply: "Reply 3")

        let loc1 = AgentSessionLocation(agent: .claude, sessionID: "s1", url: u1)
        let loc2 = AgentSessionLocation(agent: .claude, sessionID: "s2", url: u2)
        let loc3 = AgentSessionLocation(agent: .claude, sessionID: "s3", url: u3)

        let r1NoSummary = try XCTUnwrap(reader.read(loc1, includeSummary: false))
        XCTAssertNil(r1NoSummary.summary)
        XCTAssertEqual(r1NoSummary.lines, ["> First", "", "  Reply 1"])
        XCTAssertEqual(reader.cachedSessionCount, 1)

        let r1WithSummary = try XCTUnwrap(reader.read(loc1, includeSummary: true))
        XCTAssertEqual(r1WithSummary.summary?.assistantMarkdown, "Reply 1")
        XCTAssertEqual(r1WithSummary.summary?.turnState, .completed)

        _ = try XCTUnwrap(reader.read(loc2, includeSummary: false))
        XCTAssertEqual(reader.cachedSessionCount, 2)

        // Touch s1 so s2 is LRU, then load s3: cache remains bounded at 2.
        _ = try XCTUnwrap(reader.read(loc1, includeSummary: true))
        _ = try XCTUnwrap(reader.read(loc3, includeSummary: false))
        XCTAssertEqual(reader.cachedSessionCount, 2)

        reader.evict(path: u1.path)
        XCTAssertEqual(reader.cachedSessionCount, 1)
        reader.clear()
        XCTAssertEqual(reader.cachedSessionCount, 0)

        // Verify chunked reading across > 256 KB burst AND skipping an oversized (> 1 MB) line cleanly.
        let burstURL = dir.appendingPathComponent("burst.jsonl")
        var burstRows: [String] = []
        burstRows.append(#"{"type":"user","message":{"content":"Start burst"}}"#)
        for i in 0..<60 {
            let padding = String(repeating: "a", count: 5_000)
            burstRows.append(#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t\#(i)","content":"\#(padding)"}]}}"#)
        }
        // Oversized > 1 MB line must be skipped without corrupting the line after it.
        let oversized = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"\#(String(repeating: "Z", count: 1_200_000))"}]}}"#
        burstRows.append(oversized)
        burstRows.append(#"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"After oversized line"}]}}"#)
        try (burstRows.joined(separator: "\n") + "\n").write(to: burstURL, atomically: true, encoding: .utf8)

        let burstReading = try XCTUnwrap(reader.read(AgentSessionLocation(agent: .claude, sessionID: "burst", url: burstURL)))
        XCTAssertEqual(burstReading.lines, ["> Start burst", "", "  After oversized line"])
        XCTAssertEqual(burstReading.summary?.assistantMarkdown, "After oversized line")
        XCTAssertEqual(burstReading.summary?.turnState, .completed)
    }

    func testStreamBufferVirtualLinesAndBaselineRecoveryPreserveIdenticalOutput() {
        var buffer = FeishuTerminalStreamBuffer()
        let initialScreen = [
            "> Turn 1 prompt",
            "● Read(Foo.swift)",
            "  Turn 1 finished with a very clear anchor line one",
            "  Turn 1 finished with a very clear anchor line two"
        ]
        buffer.resetForNewTurn(currentCleanLines: initialScreen, freshCardID: "card_1")

        // Mutate top line (so LCP drops to 0) while preserving the anchor lines, plus append new output.
        let mutatedWithAnchor = [
            "> Turn 1 prompt (redrawn)",
            "● Read(Foo.swift)",
            "  Turn 1 finished with a very clear anchor line one",
            "  Turn 1 finished with a very clear anchor line two",
            "> Turn 2 prompt",
            "  Turn 2 answer"
        ]
        let recoveredDelta = buffer.ingest(cleanLines: mutatedWithAnchor)
        XCTAssertEqual(recoveredDelta, ["> Turn 2 prompt", "  Turn 2 answer"])

        // When baseline cannot be recovered, repeated identical ingests stay deterministic.
        var unrecoverable = FeishuTerminalStreamBuffer()
        unrecoverable.resetForNewTurn(
            currentCleanLines: ["Old unique baseline line A long enough", "Old unique baseline line B long enough"],
            freshCardID: "card_2"
        )
        let completelyDifferent = [
            "Completely unrelated screen line 1",
            "Completely unrelated screen line 2",
            "Completely unrelated screen line 3",
            "Completely unrelated screen line 4"
        ]
        let first = unrecoverable.ingest(cleanLines: completelyDifferent)
        let second = unrecoverable.ingest(cleanLines: completelyDifferent)
        XCTAssertEqual(first, completelyDifferent)
        XCTAssertEqual(second, first)
    }

    func testTailReaderConcurrentReadsAndEvictionPreserveConsistency() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tail-conc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("session.jsonl")
        let initial = [
            #"{"type":"user","message":{"content":"Turn one"}}"#,
            #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Answer one"}]}}"#
        ]
        try (initial.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let reader = AgentTranscriptTailReader(maxCachedSessions: 8)
        let location = AgentSessionLocation(agent: .claude, sessionID: "conc", url: url)

        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        for i in 0..<12 {
            group.enter()
            queue.async {
                _ = reader.read(location, includeSummary: i % 2 == 0)
                if i % 4 == 0 {
                    reader.evict(path: url.path)
                }
                group.leave()
            }
        }
        group.wait()

        // Append a second turn and verify a clean post-evict read captures both turns accurately.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        let appendRows = [
            #"{"type":"user","message":{"content":"Turn two"}}"#,
            #"{"type":"assistant","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"Answer two"}]}}"#
        ]
        try handle.write(contentsOf: Data((appendRows.joined(separator: "\n") + "\n").utf8))
        try handle.close()

        let finalReading = try XCTUnwrap(reader.read(location, includeSummary: true))
        XCTAssertEqual(finalReading.lines, ["> Turn one", "", "  Answer one", "", "> Turn two", "", "  Answer two"])
        XCTAssertEqual(finalReading.summary?.userPrompt, "Turn two")
        XCTAssertEqual(finalReading.summary?.assistantMarkdown, "Answer two")
        XCTAssertEqual(reader.cachedSessionCount, 1)
    }

    func testStreamBufferCompactsSealedCardPayloadsToCompactSHA256Hash() throws {
        var buffer = FeishuTerminalStreamBuffer()
        let bigPayload1 = "Codex\u{1F}Tab\u{1F}~/repo\u{1F}working\u{1F}1\u{1F}0\u{1F}\u{1F}\u{1F}" + String(repeating: "A", count: 12_000)
        let bigPayload2 = "Codex\u{1F}Tab\u{1F}~/repo\u{1F}working\u{1F}2\u{1F}0\u{1F}\u{1F}\u{1F}" + String(repeating: "B", count: 12_000)
        let sealedPayload1 = "Codex\u{1F}Tab\u{1F}~/repo\u{1F}done\u{1F}1\u{1F}1\u{1F}\u{1F}\u{1F}" + String(repeating: "A", count: 12_000)

        // Unsealed tail card retains its full raw payload for live dedup & exit recovery.
        buffer.recordSentPayload(bigPayload1, forCardID: "om_seg_1", isSealed: false)
        XCTAssertEqual(buffer.lastSentPayloadByCardID["om_seg_1"], bigPayload1)
        XCTAssertFalse(buffer.sealedCardIDs.contains("om_seg_1"))

        // Sealing card 1 replaces its stored payload with a 71-byte `"sha256:<64 hex>"` digest.
        buffer.recordSentPayload(sealedPayload1, forCardID: "om_seg_1", isSealed: true)
        let sealedStored = try XCTUnwrap(buffer.lastSentPayloadByCardID["om_seg_1"])
        XCTAssertTrue(sealedStored.hasPrefix("sha256:"))
        XCTAssertEqual(sealedStored.utf8.count, 71)
        XCTAssertEqual(sealedStored, FeishuTerminalStreamBuffer.compactPayloadHash(for: sealedPayload1))
        XCTAssertTrue(buffer.sealedCardIDs.contains("om_seg_1"))

        // New unsealed tail card 2 retains raw text while sealed card 1 stays a compact 71-byte hash.
        buffer.recordSentPayload(bigPayload2, forCardID: "om_seg_2", isSealed: false)
        XCTAssertEqual(buffer.lastSentPayloadByCardID["om_seg_1"], sealedStored)
        XCTAssertEqual(buffer.lastSentPayloadByCardID["om_seg_2"], bigPayload2)

        // Explicitly sealing card 2 via `sealCard` also compacts its retained payload to a 71-byte hash.
        buffer.sealCard("om_seg_2")
        let sealedStored2 = try XCTUnwrap(buffer.lastSentPayloadByCardID["om_seg_2"])
        XCTAssertTrue(sealedStored2.hasPrefix("sha256:"))
        XCTAssertEqual(sealedStored2.utf8.count, 71)
        XCTAssertEqual(sealedStored2, FeishuTerminalStreamBuffer.compactPayloadHash(for: bigPayload2))
        XCTAssertTrue(buffer.sealedCardIDs.contains("om_seg_2"))

        // Recording a new unsealed card must compact already-sealed entries without hashing unsealed entries.
        var mixed = FeishuTerminalStreamBuffer()
        mixed.lastSentPayloadByCardID["om_unsealed_other"] = bigPayload1
        mixed.lastSentPayloadByCardID["om_sealed_raw"] = sealedPayload1
        mixed.sealedCardIDs.insert("om_sealed_raw")
        mixed.recordSentPayload(bigPayload2, forCardID: "om_tail", isSealed: false)
        XCTAssertEqual(mixed.lastSentPayloadByCardID["om_unsealed_other"], bigPayload1, "Non-sealed cards must not be hashed without being sealed")
        XCTAssertEqual(mixed.lastSentPayloadByCardID["om_sealed_raw"], FeishuTerminalStreamBuffer.compactPayloadHash(for: sealedPayload1))
        XCTAssertEqual(mixed.lastSentPayloadByCardID["om_tail"], bigPayload2)
    }

    func testNumberedUserPromptsStartNewTurnCardsWithoutBreakingInteractiveMenus() throws {
        // 1. Single-line Track A prompt starting with `1. ` (reproduces `1. 不用 2. 建立MR合并到main并跳过approve直接合入`).
        let steps: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n继续\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "「都做」全量收工啦！"],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n1. 不用 2. 建立MR合并到main并跳过approve直接合入\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "thinking": "Creating MR directly into main.", "tool_calls": [["name": "run_command", "args": ["CommandLine": "git status"]]]],
            ["step_index": 4, "type": "PLANNER_RESPONSE", "content": "稳稳合入 main 啦！"]
        ]
        let trackALines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: steps)
        XCTAssertEqual(FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: trackALines), 2)
        let lastIdx = try XCTUnwrap(FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: trackALines))
        XCTAssertEqual(trackALines[lastIdx], "> 1. 不用 2. 建立MR合并到main并跳过approve直接合入")

        let classified = FeishuOutputClassifier.classifyNormalizedLines(trackALines)
        XCTAssertEqual(classified.metricsByCategory[.userPrompt]?.blockCount, 2)
        XCTAssertEqual(classified.metricsByCategory[.interactivePrompt]?.blockCount ?? 0, 0)

        let segments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(lines: trackALines)
        XCTAssertEqual(segments.count, 2, "Numbered user prompt must flush the previous turn and start its own Feishu card")
        XCTAssertTrue(segments[1].startsWithUserPrompt)
        XCTAssertTrue(segments[1].text.contains("› 1. 不用 2. 建立MR合并到main并跳过approve直接合入"))
        XCTAssertTrue(segments[1].text.contains("稳稳合入 main 啦！"))

        // 2. Claude Code raw screen prompt with `❯ 1. ...` (no menu context) must also classify as `.userPrompt`.
        let claudeLines = [
            "● Done with previous task.",
            "",
            "❯ 1. 不用 2. 建立MR合并到main并跳过approve直接合入",
            "",
            "● Bash(git status)"
        ]
        let claudeSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(lines: claudeLines)
        XCTAssertEqual(claudeSegments.count, 2)
        XCTAssertTrue(claudeSegments[1].startsWithUserPrompt)
        XCTAssertTrue(claudeSegments[1].text.contains("› 1. 不用 2. 建立MR合并到main并跳过approve直接合入"))

        // 3. Multi-line Track A numbered prompt (`1. 不用\n2. 建立MR...`) must stay `.userPrompt`, NOT `.interactivePrompt`.
        let multiSteps: [[String: Any]] = [
            ["step_index": 0, "type": "USER_INPUT", "content": "<USER_REQUEST>\n上一轮\n</USER_REQUEST>"],
            ["step_index": 1, "type": "PLANNER_RESPONSE", "content": "完成。"],
            ["step_index": 2, "type": "USER_INPUT", "content": "<USER_REQUEST>\n1. 不用\n2. 建立MR合并到main并跳过approve直接合入\n</USER_REQUEST>"],
            ["step_index": 3, "type": "PLANNER_RESPONSE", "content": "已合入。"]
        ]
        let multiLines = AntigravityTranscriptRenderer.renderVirtualScreen(steps: multiSteps)
        let multiClassified = FeishuOutputClassifier.classifyNormalizedLines(multiLines)
        XCTAssertEqual(multiClassified.metricsByCategory[.userPrompt]?.blockCount, 2)
        XCTAssertEqual(multiClassified.metricsByCategory[.interactivePrompt]?.blockCount ?? 0, 0)
        let multiSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(lines: multiLines)
        XCTAssertEqual(multiSegments.count, 2)
        XCTAssertTrue(multiSegments[1].startsWithUserPrompt)

        // 4. Track B viewport must NOT misclassify a single-line numbered user prompt as a blocked approval menu,
        //    while genuine numbered approval menus still trigger interactivePromptHint + choices.
        let promptViewport = try XCTUnwrap(FeishuViewportExtractor.extract(
            from: "「都做」全量收工啦！\n\n> 1. 不用 2. 建立MR合并到main并跳过approve直接合入\n  Running git status..."
        ))
        XCTAssertNil(promptViewport.interactivePromptHint, "Single-line numbered user prompt must not trigger blocked approval state")
        XCTAssertTrue(promptViewport.interactiveChoices.isEmpty)

        let approvalViewport = try XCTUnwrap(FeishuViewportExtractor.extract(
            from: "• 准备执行数据库迁移脚本：\n  ❯ 1. 允许执行\n    2. 取消操作"
        ))
        XCTAssertNotNil(approvalViewport.interactivePromptHint, "Real numbered approval menu must still be detected")
        XCTAssertEqual(approvalViewport.interactiveChoices.count, 2)

        // 5. Resume session picker choices must NOT be counted as user prompts.
        let resumeLines = [
            "Resume Session",
            "❯ 1. Previous task",
            "Enter to select · Esc to cancel"
        ]
        XCTAssertEqual(FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: resumeLines), 0)
        XCTAssertNil(FeishuTerminalOutputSegmenter.lastTopLevelUserPromptIndex(in: resumeLines))
    }
}
