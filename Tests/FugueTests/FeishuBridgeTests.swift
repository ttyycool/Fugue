import CryptoKit
import Darwin
import FugueCodingAgents
import os
import XCTest
import CTerminal
@testable import Fugue
import FugueTestDefaults

final class FeishuBridgeTests: XCTestCase {
    var suiteName: String!
    var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue-feishu-tests-" + UUID().uuidString)
        defaults = TestDefaults.suite(suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removeTestSuite(named: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    /// The settings fugue-server's Web Shell page takes as its desktop preferences
    /// (`webshell.set_appearance`'s `defaults`), read from the active window's model.
    @MainActor
    func testWebShellPreferenceDefaultsCarryTheDesktopsSettings() throws {
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.colorScheme = .dark
        model.paneStyle = .compact
        model.tabStyle = .left
        model.fontSize = 15
        var behavior = model.terminalBehavior
        behavior.cursor.style = .bar
        behavior.cursor.blinkSpeed = .off
        model.terminalBehavior = behavior
        var padding = model.terminalPadding
        padding.horizontal = 12
        padding.vertical = 8
        model.terminalPadding = padding
        var typography = model.typography
        typography.lineHeightAdjustment = 10
        model.typography = typography
        model.language = .simplifiedChinese
        var notifications = model.notifications
        notifications[.done].dockBadge = false
        model.notifications = notifications

        let prefs = FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model)
        XCTAssertEqual(prefs["colorScheme"] as? String, "dark")
        XCTAssertEqual(prefs["paneStyle"] as? String, "compact")
        XCTAssertEqual(prefs["tabStyle"] as? String, "left")
        XCTAssertEqual(prefs["paneHeaders"] as? Bool, model.showsPaneHeaders)
        XCTAssertEqual(prefs["fontSize"] as? Double, 15)
        XCTAssertEqual(prefs["cursorStyle"] as? String, "bar")
        XCTAssertEqual(prefs["cursorBlink"] as? String, "off")
        XCTAssertEqual(prefs["blinkMs"] as? Int, 500)
        XCTAssertEqual(prefs["paddingX"] as? Double, 12)
        XCTAssertEqual(prefs["paddingY"] as? Double, 8)
        XCTAssertEqual(prefs["lineHeight"] as? Double, 10)
        XCTAssertEqual(prefs["charSpacing"] as? Double, 0)
        XCTAssertEqual(prefs["charSpacingUnit"] as? String, "px")
        XCTAssertEqual(prefs["language"] as? String, "zh-Hans")
        XCTAssertEqual(prefs["animation"] as? String, model.animationStyle.rawValue)
        XCTAssertEqual(prefs["lightTheme"] as? String, model.themeSelection.light)
        XCTAssertEqual(prefs["darkTheme"] as? String, model.themeSelection.dark)
        XCTAssertEqual(prefs["fontFamily"] as? String, "Menlo")
        XCTAssertEqual(prefs["activityInTabs"] as? Bool, true)
        XCTAssertEqual(prefs["status.done.badge"] as? Bool, false)
        XCTAssertEqual(prefs["status.done.tabs"] as? Bool, true)
        XCTAssertEqual(prefs["status.working.notifications"] as? Bool, false, "the app's default for Working")
        // Four states, each with five switches and its sound.
        XCTAssertEqual(prefs.keys.filter { $0.hasPrefix("status.") }.count, 24)
        XCTAssertEqual(prefs["status.working.sound"] as? Bool, false, "the app's default for Working")
        XCTAssertEqual(prefs["status.blocked.soundChoice"] as? String, "attention")
        XCTAssertEqual(prefs["playSounds"] as? Bool, true)
        XCTAssertEqual(prefs["relayTarget"] as? String, model.agentRelayPreferences.defaultTarget.rawValue)
        XCTAssertEqual(prefs["relayRole"] as? String, model.agentRelayPreferences.defaultRole.rawValue)
        var relay = model.agentRelayPreferences
        relay.defaultTarget = .claude
        relay.defaultRole = .reviewAndTest
        model.agentRelayPreferences = relay
        let relayed = FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model)
        XCTAssertEqual(relayed["relayTarget"] as? String, "claude", "the relay page's default target is the app's")
        XCTAssertEqual(relayed["relayRole"] as? String, "reviewAndTest")
        XCTAssertNil(prefs["confirmPaste"], "not a desktop setting the page takes")
        // The palette's look and behaviour rows: the app's defaults, then a change of each kind.
        XCTAssertEqual(prefs["interfaceStyle"] as? String, model.interfaceAppearance.style.rawValue)
        XCTAssertEqual(prefs["tint"] as? Bool, model.interfaceAppearance.tintWithTheme)
        XCTAssertEqual(prefs["autobalance"] as? Bool, model.autobalanceSplits)
        XCTAssertEqual(prefs["textContrast"] as? Bool, model.effectiveTextContrast)
        XCTAssertEqual(prefs["inactiveFade"] as? String, model.inactivePaneFade.rawValue)
        XCTAssertEqual(prefs["fadeInactiveWindows"] as? Bool, model.fadeInactiveWindows)
        XCTAssertEqual(prefs["tabButton.commandPalette"] as? Bool, model.isTabButtonVisible(.commandPalette))
        XCTAssertEqual(prefs["paneButton.closePane"] as? Bool, model.isPaneButtonVisible(.closePane))
        var selection = TerminalSelectionPreferences()
        selection.copyOnSelection = true
        selection.background = .cellForeground
        var lookTypography = TerminalTypography()
        lookTypography.ligatures = false
        lookTypography.boldItalic = .boldOnly
        var input = TerminalInputPreferences()
        input.optionKey = .leftSendsAlt
        input.smoothScrolling = true
        var paneBehavior = PaneBehaviorPreferences()
        paneBehavior.focusFollowsMouse = true
        paneBehavior.highlightActivePane = true
        paneBehavior.highlightColor = .custom
        paneBehavior.customHighlightHex = "#FF8800"
        var icons = TabIconPreferences()
        icons.maximumIcons = 0
        icons.colorMode = .activeTabs
        var glass = WorkspaceInterfaceAppearance()
        glass.style = .glass
        glass.tintWithTheme = false
        var forced = TerminalCursorPreferences()
        forced.forceStyle = true
        var quietNotifications = NotificationPreferences()
        quietNotifications.includeIdleProcesses = false
        quietNotifications.terminalNotifications = false
        let look = FeishuBridgeCoordinator.webShellLookPreferences(
            interface: glass, selection: selection, typography: lookTypography, cursor: forced, input: input,
            paneBehavior: paneBehavior, accentHex: "#007AFF", autobalanceSplits: false, textContrast: false, tabIcons: icons,
            sidebarTextPointSize: 14, inactivePaneFade: .content, fadeInactiveWindows: false,
            hiddenTabButtons: [.newTab], hiddenPaneButtons: [.floatPane, .zoomPane], preferGeneratedTitles: false, notifications: quietNotifications)
        let expected: [String: Any] = [
            "interfaceStyle": "glass", "tint": false, "selectionFg": "theme", "selectionBg": "cellForeground", "copyOnSelect": true,
            "ligatures": false, "boldItalic": "boldOnly", "forceCursor": true, "optionKey": "leftSendsAlt", "smoothScrolling": true,
            "autobalance": false, "focusFollowsMouse": true, "activeBorder": true, "activeBorderColor": "custom",
            "activeBorderHex": "#FF8800", "activeBorderOpacity": 0.85, "activeBorderAnimation": "fade", "textContrast": false,
            "tabIconCount": 0, "tabIconColor": "activeTabs", "sidebarTextSize": 14, "inactiveFade": "content",
            "fadeInactiveWindows": false, "tabButton.activity": true, "tabButton.commandPalette": true, "tabButton.newTab": false,
            "paneButton.splitRight": true, "paneButton.splitDown": true, "paneButton.floatPane": false, "paneButton.zoomPane": false,
            "paneButton.minimizeFloating": true, "paneButton.closePane": true, "preferGeneratedTitles": false,
            "includeIdleProcesses": false, "showProcessesInActivity": true, "terminalNotifications": false,
        ]
        XCTAssertEqual(NSDictionary(dictionary: look), NSDictionary(dictionary: expected))
        paneBehavior.highlightColor = .accent
        let accent = FeishuBridgeCoordinator.webShellLookPreferences(
            interface: glass, selection: selection, typography: lookTypography, cursor: forced, input: input,
            paneBehavior: paneBehavior, accentHex: "#007AFF", autobalanceSplits: false, textContrast: false, tabIcons: icons,
            sidebarTextPointSize: nil, inactivePaneFade: .content, fadeInactiveWindows: false, hiddenTabButtons: [], hiddenPaneButtons: [])
        XCTAssertEqual(accent["activeBorderHex"] as? String, "#007AFF", "the page cannot read the Mac's accent colour")
        XCTAssertEqual(accent["sidebarTextSize"] as? Int, 0, "System")

        // Out of the page's ranges: clamped, never sent as is.
        var wide = TerminalTypography()
        wide.lineHeightAdjustment = 250
        wide.characterSpacingUnit = .percent
        wide.characterSpacing = 180
        var slow = TerminalCursorPreferences()
        slow.blinkSpeed = .custom
        slow.blinkIntervalMilliseconds = 9_000
        let clamped = FeishuBridgeCoordinator.webShellPreferenceDefaults(
            colorScheme: .auto, themeSelection: WorkspaceThemeSelection(), tabStyle: .above, paneStyle: .comfortable,
            showsPaneHeaders: true, fontFamily: "Bad;Font", fontSize: 72, typography: wide,
            padding: TerminalPaddingPreferences(), cursor: slow, animationStyle: .snappy, language: .system,
            notifications: NotificationPreferences())
        XCTAssertEqual(clamped["fontSize"] as? Double, 64)
        XCTAssertEqual(clamped["lineHeight"] as? Double, 200)
        XCTAssertEqual(clamped["charSpacing"] as? Double, 100)
        XCTAssertEqual(clamped["charSpacingUnit"] as? String, "%")
        XCTAssertEqual(clamped["blinkMs"] as? Int, 2000)
        XCTAssertNil(clamped["fontFamily"], "a name the page would refuse is left out")

        // The push: the theme, the catalog and the defaults; a change of any setting changes what
        // is compared, so it is sent again.
        let params = FeishuBridgeCoordinator.webShellAppearanceParams(themeID: model.themeID, defaults: prefs)
        XCTAssertEqual((params["defaults"] as? [String: Any])?["paneStyle"] as? String, "compact")
        XCTAssertNotNil(params["themes"] as? [[String: Any]])
        XCTAssertNil(FeishuBridgeCoordinator.webShellAppearanceParams(themeID: nil)["defaults"], "no window: the server keeps its defaults")
        let before = FeishuBridgeCoordinator.webShellAppearanceSignature(themeID: model.themeID, defaults: prefs)
        model.fontSize = 16
        let after = FeishuBridgeCoordinator.webShellAppearanceSignature(
            themeID: model.themeID, defaults: FeishuBridgeCoordinator.webShellPreferenceDefaults(model: model))
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(before, FeishuBridgeCoordinator.webShellAppearanceSignature(themeID: model.themeID, defaults: prefs))
    }

    func testPreferencesPersistenceAndKeychainSecretStorage() throws {
        XCTAssertEqual(FeishuBridgePreferences.load(defaults), .standard)

        var chatPrefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_test_app_1",
            appSecret: "secret_xyz_123",
            targetID: "oc_group_999",
            receiveIDType: .chatID,
            domain: .feishu
        )
        XCTAssertEqual(chatPrefs.trimmedAppID, "cli_test_app_1")
        XCTAssertEqual(chatPrefs.trimmedAppSecret, "secret_xyz_123")
        XCTAssertEqual(chatPrefs.trimmedTargetID, "oc_group_999")
        XCTAssertEqual(chatPrefs.effectiveReceiveIDType, .chatID)
        XCTAssertEqual(chatPrefs.domain, .feishu)
        XCTAssertTrue(chatPrefs.isConfigured)

        chatPrefs.targetID = "ou_user_abc"
        XCTAssertEqual(chatPrefs.effectiveReceiveIDType, .openID)

        let larkPrefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_section_001",
            appSecret: "sec_section_002",
            targetID: "ou_section_user",
            receiveIDType: .openID,
            domain: .lark
        )
        XCTAssertEqual(larkPrefs.trimmedAppID, "cli_section_001")
        XCTAssertEqual(larkPrefs.trimmedAppSecret, "sec_section_002")
        XCTAssertEqual(larkPrefs.trimmedTargetID, "ou_section_user")
        XCTAssertEqual(larkPrefs.effectiveReceiveIDType, .openID)
        XCTAssertEqual(larkPrefs.domain, .lark)

        larkPrefs.save(defaults, postNotification: false)
        let rawDefaultsData = try XCTUnwrap(defaults.data(forKey: FeishuBridgePreferences.defaultsKey))
        let rawDefaultsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rawDefaultsData) as? [String: Any])
        XCTAssertEqual(rawDefaultsJSON["appSecret"] as? String, "", "AppSecret must not remain in plaintext UserDefaults")
        let reloaded = FeishuBridgePreferences.load(defaults)
        XCTAssertEqual(reloaded.trimmedAppSecret, "sec_section_002")
        XCTAssertEqual(reloaded.domain, .lark)
    }

    func testTrackAClaudeAndCodexJSONLExtractorsForAgentRelay() throws {
        let claudeJSONL = """
        {"type":"user","message":{"role":"user","content":"Implement multi-segment terminal streaming"}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Inspecting terminal capture"},{"type":"tool_use","name":"Read","input":{"file_path":"/Users/developer/repos/Fugue/Sources/Fugue/TerminalPane.swift"}},{"type":"tool_use","name":"Bash","input":{"command":"swift test --filter FeishuBridgeTests"}}]}}
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Implemented pure terminal segment streaming."}]}}
        """
        let extracted = try XCTUnwrap(FeishuTranscriptExtractor.parseClaudeJSONL(claudeJSONL))
        XCTAssertEqual(extracted.userPrompt, "Implement multi-segment terminal streaming")
        XCTAssertEqual(extracted.assistantMarkdown, "Implemented pure terminal segment streaming.")
        XCTAssertEqual(extracted.recentTools.count, 2)
        XCTAssertEqual(extracted.recentTools[0], FeishuToolSummary(name: "Read", detail: "TerminalPane.swift"))

        let codexJSONL = """
        {"type":"event_msg","payload":{"type":"user_message","message":"Fix the WebSocket reconnect"}}
        {"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\\"cmd\\":\\"git status -sb\\"}"}}
        {"type":"event_msg","payload":{"type":"agent_message","message":"Reconnection backoff is now configured."}}
        """
        let codexExtracted = try XCTUnwrap(FeishuTranscriptExtractor.parseCodexJSONL(codexJSONL))
        XCTAssertEqual(codexExtracted.userPrompt, "Fix the WebSocket reconnect")
        XCTAssertEqual(codexExtracted.assistantMarkdown, "Reconnection backoff is now configured.")
        XCTAssertEqual(codexExtracted.recentTools, [FeishuToolSummary(name: "exec_command", detail: "git status -sb")])
    }

    func testSettingsSearchFindsFeishuBridgeInEnglishAndChinese() {
        defer { Localization.shared.set(.english) }
        for language in [AppLanguage.english, .simplifiedChinese] {
            Localization.shared.set(language)
            let navigation = SettingsNavigation()
            navigation.query = language == .simplifiedChinese ? "飞书" : "feishu"
            XCTAssertTrue(navigation.results.contains { $0.id == "feishu-bridge" })
            XCTAssertTrue(navigation.resultPages.contains(.integrations))

            navigation.query = language == .simplifiedChinese ? "自动同步" : "auto-sync"
            XCTAssertTrue(navigation.results.contains { $0.id == "feishu-dual-track" && $0.page == .integrations })

            navigation.query = language == .simplifiedChinese ? "默认接力搭档" : "default partner"
            XCTAssertFalse(navigation.results.contains { $0.id == "agent-relay" })
        }
    }

    func testTerminalOutputSegmenterStripsIdleChromeSplitsLogicalSegmentsAndPaginates() throws {
        let rawCapture = """
        Claude Code v2.1.0 ~/repos/Fugue

        > Analyze FocusTests.swift

        ⏺ Let me inspect FocusTests.swift and WorkspaceWindow.swift first.

        ⏺ Read(Tests/FugueTests/FocusTests.swift)
          ⎿  Read 85 lines
        ⏺ Grep(makeFirstResponder)
          ⎿  Found 4 matches across 2 files

        ⏺ Here is the root cause:
          ```swift
          // Inside fenced code block:
          // ⏺ Bash(echo should not split inside code fence)
          window.makeFirstResponder(surfaceView)
          ```

        ────────────────────────────────────────
        >
        ────────────────────────────────────────
          ? for shortcuts
        """

        let cleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: rawCapture)
        let joinedCleaned = cleaned.joined(separator: "\n")
        XCTAssertFalse(joinedCleaned.contains("? for shortcuts"), "Idle footer shortcut bar must be stripped")
        XCTAssertFalse(joinedCleaned.hasSuffix(">"), "Empty bottom TUI input box must be stripped")

        let segments = FeishuTerminalOutputSegmenter.segment(lines: cleaned)
        XCTAssertEqual(segments.count, 1, "One turn under the card limit must stay on ONE card with chronological content intact")
        XCTAssertTrue(segments[0].contains("Analyze FocusTests.swift"))
        XCTAssertTrue(segments[0].contains("⏺ Let me inspect FocusTests.swift"))
        XCTAssertTrue(segments[0].contains("⏺ Read(Tests/FugueTests/FocusTests.swift)"))
        XCTAssertTrue(segments[0].contains("⏺ Grep(makeFirstResponder)"))
        XCTAssertTrue(segments[0].contains("⏺ Here is the root cause:"))
        XCTAssertTrue(segments[0].contains("window.makeFirstResponder(surfaceView)"))

        // Interactive confirmation prompts at the bottom MUST be preserved (never stripped as idle chrome)
        let confirmCapture = """
        ⏺ Edit(Sources/Fugue/WorkspaceWindow.swift)
          Do you want to make this edit to WorkspaceWindow.swift?
          ❯ 1. Yes
            2. No (esc)
        """
        let confirmCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(from: confirmCapture)
        XCTAssertTrue(confirmCleaned.joined(separator: "\n").contains("❯ 1. Yes"))

        // Deterministic pagination: page 1 stays byte-for-byte identical while page 2 grows!
        let paragraphChunk = (1...25).map { "Line \($0): Detailed terminal log output with diagnostics." }.joined(separator: "\n")
        let mediumText = paragraphChunk
        let longerText = paragraphChunk + "\n\n" + (26...45).map { "Line \($0): Additional streaming continuation." }.joined(separator: "\n")
        let pagesBefore = FeishuTerminalOutputSegmenter.paginateDeterministically(mediumText, maxCharacters: 600)
        let pagesAfter = FeishuTerminalOutputSegmenter.paginateDeterministically(longerText, maxCharacters: 600)
        XCTAssertGreaterThanOrEqual(pagesBefore.count, 2)
        XCTAssertGreaterThan(pagesAfter.count, pagesBefore.count)
        XCTAssertEqual(pagesBefore[0], pagesAfter[0], "Completed pagination pages must remain immutable as tail grows")

        // Alternate screen scroll-up stitching in FeishuTerminalStreamBuffer
        var streamBuffer = FeishuTerminalStreamBuffer()
        let screen0 = (1...10).map { "Row \($0)" }
        streamBuffer.resetForNewTurn(currentCleanLines: screen0, freshCardID: "om_c1")
        XCTAssertTrue(streamBuffer.ingest(cleanLines: screen0).isEmpty)

        // Screen scrolls up by 3 lines (`Row 4 ... Row 13`)
        let screen1 = (4...13).map { "Row \($0)" }
        let delta1 = streamBuffer.ingest(cleanLines: screen1)
        XCTAssertEqual(delta1, ["Row 11", "Row 12", "Row 13"])

        // When earlier historical lines mutate/evict (breaking longestCommonPrefix at index 0),
        // suffix-anchor recovery must keep old replies out of the active turn's delta.
        var anchoredBuffer = FeishuTerminalStreamBuffer()
        let oldTurnHistory = [
            "› 构建先",
            "已启动 sh scripts/build.sh 进行 Release 构建，等待完成。",
            "已完成 Release 构建（sh scripts/build.sh，耗时 123.25s，退出码 0），生成并签名：",
            "• dist/Fugue.app",
            "或者你也可以直接运行 dist/Fugue.app 验证效果。",
            "⠋ Thinking..."
        ]
        anchoredBuffer.resetForNewTurn(currentCleanLines: oldTurnHistory, freshCardID: "om_c2")
        let nextTickAfterMutation = [
            "已启动 sh scripts/build.sh 进行 Release 构建，等待完成。",
            "已完成 Release 构建（sh scripts/build.sh，耗时 123.25s，退出码 0），生成并签名：",
            "• dist/Fugue.app",
            "或者你也可以直接运行 dist/Fugue.app 验证效果。",
            "新的提问响应第一行"
        ]
        let recoveredDelta = anchoredBuffer.ingest(cleanLines: nextTickAfterMutation)
        XCTAssertEqual(recoveredDelta, ["新的提问响应第一行"])
    }

    @MainActor
    func testAgentAgnosticCursorGeometryStripsArbitraryUnknownAgentComposerAndCustomStatusline() throws {
        let model = WorkspaceModel(cwd: "/Users/developer/repos/Fugue", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.newTab(
            cwd: "/Users/developer/repos/Fugue",
            command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"])
        )
        let pane = try XCTUnwrap(model.focusedPane)
        pane.title = "other-agent"

        // Render a hypothetical Agent TUI whose placeholder text and custom status bar match ZERO hardcoded keywords,
        // parking the visible VT cursor right after `❯ ` on row 20 (`\u{1b}[20;3H`, 1-indexed -> row 19, col 2).
        let ansiScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n\r\n",
            "• 服务运行正常，监听端口 8080。\r\n",
            "\u{1b}[19;1H────────────────────────────────────────────",
            "\u{1b}[20;1H❯ \u{1b}[2m随便输入任何需求（按 Tab 切换模式）\u{1b}[0m",
            "\u{1b}[21;1H────────────────────────────────────────────",
            "\u{1b}[22;1H[CustomStatusPlugin] 余额 ¥99.20 | 延迟 42ms | 节点 cn-north",
            "\u{1b}[20;3H\u{1b}[?25h"
        ].joined()
        let bytes = Array(ansiScene.utf8)
        tc_terminal_write(pane.engine, bytes, bytes.count)

        let snap = try XCTUnwrap(pane.viewportCursorSnapshot())
        XCTAssertEqual(snap.cursorRow, 19)
        XCTAssertEqual(snap.cursorColumn, 2)
        XCTAssertTrue(snap.cursorVisible)

        let cleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: snap
        )
        let joined = cleaned.joined(separator: "\n")
        XCTAssertFalse(joined.contains("随便输入任何需求"), "Cursor-geometry slicer must strip unknown placeholder text in any language")
        XCTAssertFalse(joined.contains("CustomStatusPlugin"), "Cursor-geometry slicer must strip arbitrary custom status bars below the composer")
        XCTAssertEqual(cleaned.last, "• 服务运行正常，监听端口 8080。")
        XCTAssertEqual(FeishuTerminalOutputSegmenter.segment(lines: cleaned).count, 1)

        // Ensure interactive numbered approval menus (`❯ 1. 允许执行`) are NEVER stripped even if cursor sits nearby
        let menuScene = [
            "\u{1b}[2J\u{1b}[H",
            "• 准备执行数据库迁移脚本：\r\n",
            "  ❯ 1. 允许执行\r\n",
            "    2. 取消操作\u{1b}[2;5H\u{1b}[?25h"
        ].joined()
        let menuBytes = Array(menuScene.utf8)
        tc_terminal_write(pane.engine, menuBytes, menuBytes.count)
        let menuClean = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: pane.viewportCursorSnapshot()
        )
        XCTAssertTrue(menuClean.joined(separator: "\n").contains("❯ 1. 允许执行"), "Interactive approval choices must never be stripped")

        // Typing an active draft inside a borderless bottom composer (cursor after typed characters)
        // must also be hidden while preserving earlier submitted prompts and agent output.
        let typingDraftScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n",
            "• 服务运行正常，监听端口 8080。\r\n",
            "\u{1b}[21;1H› 正在终端里打字还没提交\u{1b}[22;1H? for shortcuts\u{1b}[21;15H\u{1b}[?25h"
        ].joined()
        let draftBytes = Array(typingDraftScene.utf8)
        tc_terminal_write(pane.engine, draftBytes, draftBytes.count)
        let draftSnap = try XCTUnwrap(pane.viewportCursorSnapshot())
        XCTAssertEqual(draftSnap.cursorRow, 20)
        XCTAssertGreaterThan(draftSnap.cursorColumn, 2)
        let draftCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: draftSnap
        ).joined(separator: "\n")
        XCTAssertTrue(draftCleaned.contains("❯ 检查当前服务状态"))
        XCTAssertTrue(draftCleaned.contains("• 服务运行正常，监听端口 8080。"))
        XCTAssertFalse(draftCleaned.contains("正在终端里打字还没提交"), "Active borderless composer draft under cursor must be stripped")

        // Borderless agent reply directly below a submitted prompt with cursor at end of streaming text
        // must NEVER be misclassified as a multi-line draft composer.
        let streamingReplyScene = [
            "\u{1b}[2J\u{1b}[H",
            "❯ 检查当前服务状态\r\n",
            "The tracker file reflects Feishu table data and migration statuses. The `lark-cli` tool directly updates the Feishu table. Analyzing\u{1b}[?25h"
        ].joined()
        let replyBytes = Array(streamingReplyScene.utf8)
        tc_terminal_write(pane.engine, replyBytes, replyBytes.count)
        let replySnap = try XCTUnwrap(pane.viewportCursorSnapshot())
        let replyCleaned = FeishuTerminalOutputSegmenter.cleanTerminalLines(
            from: pane.capture(),
            viewportSnapshot: replySnap
        ).joined(separator: "\n")
        XCTAssertTrue(replyCleaned.contains("The tracker file reflects Feishu table data and migration statuses."))
        XCTAssertTrue(replyCleaned.contains("Analyzing"))
    }

    func testFeishuBridgePreferencesIgnoresRemovedLegacyStreamKeys() throws {
        let legacyJSON = """
        {
            "format": "fugue-feishu-bridge-v1",
            "enabled": true,
            "appID": "cli_legacy",
            "targetID": "oc_legacy",
            "streamTranscript": false,
            "streamViewport": false,
            "autoBindAgentPanes": false
        }
        """
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.appID, "cli_legacy")
        XCTAssertEqual(decoded.targetID, "oc_legacy")
        XCTAssertFalse(decoded.autoBindAgentPanes)
        XCTAssertNil(decoded.json["streamTranscript"])
        XCTAssertNil(decoded.json["streamViewport"])
    }

    func testPreferencesKeepGroupLayoutAndIgnoreTheRetiredDirectMessageKey() throws {
        let stored = Data(#"{"format":"fugue-feishu-bridge-v1","appID":"cli_x","p2pSessionLayout":"flat","groupSessionLayout":"flat"}"#.utf8)
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: stored)
        XCTAssertEqual(decoded.appID, "cli_x")
        XCTAssertTrue(decoded.isGroupFlatChatEnabled)

        let unknown = Data(#"{"format":"fugue-feishu-bridge-v1","groupSessionLayout":"from-the-future"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(FeishuBridgePreferences.self, from: unknown).isGroupFlatChatEnabled)
    }

    /// fugue-server always renames flat groups after their session and fixes the multi-bot rule:
    /// the switches an earlier build stored for them (`autoRenameFlatGroups`, `multiBotPolicy`)
    /// are read past, whatever they hold, and are gone at the next save.
    func testPreferencesDefaultToMentionFreeAndSkipRetiredGroupSwitches() throws {
        let prefs = FeishuBridgePreferences()
        XCTAssertTrue(prefs.groupMentionFree)
        XCTAssertFalse(prefs.isGroupFlatChatEnabled)

        let old = Data(#"{"format":"fugue-feishu-bridge-v1","groupSessionLayout":"flat","autoRenameFlatGroups":false,"multiBotPolicy":"actAsPrimary"}"#.utf8)
        let decodedOld = try JSONDecoder().decode(FeishuBridgePreferences.self, from: old)
        XCTAssertTrue(decodedOld.groupMentionFree)
        XCTAssertTrue(decodedOld.isGroupFlatChatEnabled)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decodedOld)) as? [String: Any])
        XCTAssertEqual(saved["groupSessionLayout"] as? String, "flat")
        for key in FeishuBridgePreferences.retiredKeys {
            XCTAssertNil(saved[key], "\(key) is not saved again")
        }

        let odd = Data(#"{"format":"fugue-feishu-bridge-v1","multiBotPolicy":"from-the-future","autoRenameFlatGroups":"yes","groupMentionFree":false}"#.utf8)
        let decodedOdd = try JSONDecoder().decode(FeishuBridgePreferences.self, from: odd)
        XCTAssertFalse(decodedOdd.groupMentionFree, "A retired key of another shape does not cost the other settings")
        XCTAssertFalse(decodedOdd.isGroupFlatChatEnabled)

        var custom = FeishuBridgePreferences(groupSessionLayout: .flat)
        custom.groupMentionFree = false
        let roundTripped = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(roundTripped, custom)
    }

    @MainActor
    func testRepostSettingSurvivesEncodingAndOldSettings() throws {
        var prefs = FeishuBridgePreferences()
        prefs.repostFinishedTurnCards = true
        let decoded = try JSONDecoder().decode(FeishuBridgePreferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertTrue(decoded.repostFinishedTurnCards)
        let old = try JSONDecoder().decode(FeishuBridgePreferences.self, from: Data(#"{"format":"fugue-feishu-bridge-v1"}"#.utf8))
        XCTAssertFalse(old.repostFinishedTurnCards)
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

    func testCardFooterPreferencesRoundTripAndLegacyDefaults() throws {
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
}
