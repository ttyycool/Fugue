import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleRoutingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("fugue.tests.feishu.schedule.routing.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
    }

    override func tearDown() {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        Localization.shared.set(.english)
        super.tearDown()
    }

    // MARK: - Helpers

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(identifier: "Asia/Shanghai")
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return comps.date!
    }

    private func makeSampleTask(
        id: String = "task-1",
        name: String = "Daily Brief",
        target: FeishuScheduleTarget = .inherit,
        deliveryMode: FeishuScheduledTask.DeliveryMode = .launchAgent,
        titleTemplate: String? = nil,
        agent: FeishuLauncherAgent = .claude,
        workingDirectory: String = "/tmp",
        prompt: String = "Summarize today's updates"
    ) -> FeishuScheduledTask {
        FeishuScheduledTask(
            id: id,
            name: name,
            state: .active,
            trigger: .cron(expression: "30 9 * * *", timeZoneID: "Asia/Shanghai"),
            agent: agent,
            workingDirectory: workingDirectory,
            prompt: prompt,
            target: target,
            deliveryMode: deliveryMode,
            titleTemplate: titleTemplate
        )
    }

    private func makeTopicBinding(
        paneID: UUID = UUID(),
        rootMessageID: String = "om_root_1",
        chatID: String? = "oc_chat_1",
        chatType: String? = "group",
        layout: FeishuSessionLayout = .topic,
        activityState: FeishuAgentActivityState = .working,
        scheduledTaskID: String? = nil,
        customTopicTitle: String? = nil
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: rootMessageID,
            streamingMessageID: "om_seg_1",
            workspaceName: "DemoWS",
            tabTitle: "Claude Code",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: activityState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: chatID,
            chatType: chatType,
            scheduledTaskID: scheduledTaskID,
            customTopicTitle: customTopicTitle
        )
        binding.recordRootThread(messageID: rootMessageID, chatID: chatID, chatType: chatType, layout: layout)
        return binding
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        models: [WorkspaceModel] = []
    ) -> (coordinator: FeishuBridgeCoordinator, mock: MockFeishuMessaging, delivered: () -> [(paneID: UUID, text: String)]) {
        let mock = MockFeishuMessaging()
        mock.identityToReturn = FeishuBotIdentity(
            botName: "Fugue",
            avatarURL: nil,
            chatName: nil,
            chatMode: prefs.effectiveReceiveIDType == .openID ? "p2p" : "group",
            botOpenID: "ou_bot_fugue"
        )
        var delivered: [(paneID: UUID, text: String)] = []
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: mock,
            modelsProvider: { models }
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_fugue"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
        coordinator.textDeliveryObserver = { paneID, text, _ in
            delivered.append((paneID, text))
        }
        coordinator.paneSpawner = { ws, cwd, label in
            ws.newTab(
                cwd: cwd,
                command: TerminalLaunchCommand(arguments: ["/usr/bin/tail", "-f", "/dev/null"]),
                label: label,
                focus: true
            )
        }
        coordinator.setPreferences(prefs)
        coordinator.workCalendarFileURL = nil
        return (coordinator, mock, { delivered })
    }

    @MainActor
    private func waitForProcess(in pane: TerminalPane) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            _ = pane.liveForegroundProcessAndDirectoryForCapture()
            if pane.controlMetrics.pid > 0 { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Pane never started a foreground process")
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func firstMarkdownContent(in cardData: Data) throws -> String {
        let obj = try decodeJSON(cardData)
        let body = try XCTUnwrap(obj["body"] as? [String: Any])
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        let first = try XCTUnwrap(elements.first)
        return try XCTUnwrap(first["content"] as? String)
    }

    // MARK: - 2. Session-Bound Group & Schedule-Dedicated Group Predicates

    func testSessionBoundGroupAndDedicatedScheduleGroupPredicates() {
        let flatPane = UUID()
        let groupBindings: [String: FeishuGroupBinding] = [
            "oc_flat_bound": FeishuGroupBinding(chatID: "oc_flat_bound", chatName: "Flat", paneID: flatPane, boundAt: Date())
        ]

        let regularTopicPane = UUID()
        var regularTopic = makeTopicBinding(
            paneID: regularTopicPane,
            rootMessageID: "om_reg_1",
            chatID: "oc_regular_topic",
            chatType: "group",
            layout: .topic,
            activityState: .idle,
            scheduledTaskID: nil
        )
        regularTopic.recordRootThread(messageID: "om_reg_shared", chatID: "oc_shared_topic", chatType: "group", layout: .topic)

        let scheduledPane = UUID()
        let scheduledTopic = makeTopicBinding(
            paneID: scheduledPane,
            rootMessageID: "om_sched_1",
            chatID: "oc_sched_only",
            chatType: "group",
            layout: .topic,
            activityState: .working,
            scheduledTaskID: "task-123"
        )

        let exitedPane = UUID()
        let exitedTopic = makeTopicBinding(
            paneID: exitedPane,
            rootMessageID: "om_exited_1",
            chatID: "oc_exited_group",
            chatType: "group",
            layout: .topic,
            activityState: .exited,
            scheduledTaskID: nil
        )

        let exitedRootPane = UUID()
        let exitedByRootList = makeTopicBinding(
            paneID: exitedRootPane,
            rootMessageID: "om_dead_root",
            chatID: "oc_dead_root_group",
            chatType: "group",
            layout: .topic,
            activityState: .idle,
            scheduledTaskID: nil
        )

        let dmPane = UUID()
        let dmTopic = makeTopicBinding(
            paneID: dmPane,
            rootMessageID: "om_dm_1",
            chatID: "oc_dm_chat_id",
            chatType: "p2p",
            layout: .topic,
            activityState: .working,
            scheduledTaskID: nil
        )

        let boundTopics: [UUID: FeishuTopicBinding] = [
            regularTopicPane: regularTopic,
            scheduledPane: scheduledTopic,
            exitedPane: exitedTopic,
            exitedRootPane: exitedByRootList,
            dmPane: dmTopic
        ]
        let exitedRoots: Set<String> = ["om_dead_root"]

        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_flat_bound", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_regular_topic", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertTrue(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_shared_topic", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_sched_only", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ), "Topics created by scheduled tasks must NOT make the group a session-bound group")
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_exited_group", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_dead_root_group", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_dm_chat_id", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ), "DM p2p topics must not mark an oc_ DM chat as a session-bound group")
        XCTAssertFalse(FeishuScheduleRouting.isSessionBoundGroup(
            chatID: "oc_unused", groupBindings: groupBindings, boundTopics: boundTopics, exitedRootMessageIDs: exitedRoots
        ))

        // Dedicated schedule groups come from defaultTarget or any task target.
        let tasks = [
            makeSampleTask(id: "t1", target: .inherit),
            makeSampleTask(id: "t2", target: .direct),
            makeSampleTask(id: "t3", target: .group(chatID: "oc_task_group"))
        ]
        let dedicated = FeishuScheduleRouting.dedicatedScheduleGroupIDs(
            defaultTarget: .group(chatID: "oc_default_sched"),
            tasks: tasks
        )
        XCTAssertEqual(dedicated, Set(["oc_default_sched", "oc_task_group"]))
        XCTAssertTrue(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_default_sched", defaultTarget: .group(chatID: "oc_default_sched"), tasks: tasks
        ))
        XCTAssertTrue(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_task_group", defaultTarget: .direct, tasks: tasks
        ))
        XCTAssertFalse(FeishuScheduleRouting.isScheduleDedicatedGroup(
            chatID: "oc_other", defaultTarget: .direct, tasks: tasks
        ))
    }

    // MARK: - 9. `fugue feishu title` CLI Parsing, Formatting & Execution

    func testFeishuTitleCLIParsingAndFormatting() throws {
        let env = [ControlProtocolConstants.paneEnvKey: "block:00000000-0000-0000-0000-0000000000aa"]
        let inherited = try ControlCLIParser.parse(["feishu", "title", "AI", "日报", "·", "12-01"], environment: env)
        XCTAssertEqual(inherited.request.op, "feishu")
        XCTAssertEqual(inherited.request.action, "title")
        XCTAssertEqual(inherited.request.block, "block:00000000-0000-0000-0000-0000000000aa")
        XCTAssertEqual(inherited.request.args?["title"], .string("AI 日报 · 12-01"))

        let explicitBlock = try ControlCLIParser.parse(
            ["feishu", "title", "Override Title", "-b", "block:00000000-0000-0000-0000-0000000000bb", "--json"],
            environment: env
        )
        XCTAssertEqual(explicitBlock.request.block, "block:00000000-0000-0000-0000-0000000000bb")
        XCTAssertEqual(explicitBlock.request.args?["title"], .string("Override Title"))
        XCTAssertTrue(explicitBlock.json)

        // Empty title & send-only flags must be rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title"], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "   "], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "Hello", "--chat", "oc_1"], environment: env))
        XCTAssertThrowsError(try ControlCLIParser.parse(["feishu", "title", "Hello", "--content-file", "x.md"], environment: env))

        let formatted = ControlCLIFormatter.formatFeishu(
            ["root_message_id": "om_root_9", "title": "AI 日报"],
            subcommand: "title"
        )
        XCTAssertEqual(formatted, "Updated topic title (om_root_9): AI 日报")
    }

    // MARK: - 10. `fugue feishu send --content-file` CLI Parsing & Long-Body Chunking

    func testFeishuSendContentFileCLIParsingAndValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-content-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let reportURL = tempDir.appendingPathComponent("report.md")
        try "# Daily Report\n\n- Item 1\n- 中文条目\n".write(to: reportURL, atomically: true, encoding: .utf8)

        let originalCWD = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(tempDir.path))
        defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCWD) }

        // Relative path resolved against CLI current directory; stdin closure must NOT be called.
        var stdinCalled = false
        let parsed = try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "--title", "Report", "--chat", "oc_123"],
            environment: [:],
            stdinData: {
                stdinCalled = true
                return Data("should not read stdin".utf8)
            }
        )
        XCTAssertFalse(stdinCalled)
        XCTAssertEqual(parsed.request.action, "send")
        XCTAssertEqual(parsed.request.args?["text"], .string("# Daily Report\n\n- Item 1\n- 中文条目\n"))
        XCTAssertEqual(parsed.request.args?["title"], .string("Report"))
        XCTAssertEqual(parsed.request.args?["chat_id"], .string("oc_123"))

        // Inline `--content-file=PATH` and `--text` option also work.
        let inlineParsed = try ControlCLIParser.parse(
            ["feishu", "send", "--content-file=report.md", "--text"],
            environment: [:]
        )
        XCTAssertEqual(inlineParsed.request.args?["mode"], .string("text"))
        XCTAssertEqual(inlineParsed.request.args?["text"], .string("# Daily Report\n\n- Item 1\n- 中文条目\n"))

        // Mutually exclusive with positional TEXT (and `-`).
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "inline text", "--content-file", "report.md"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "-"],
            environment: [:]
        ))

        // Duplicate --content-file rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "report.md", "--content-file", "report.md"],
            environment: [:]
        ))

        // Missing file, directory, empty file, invalid UTF-8, and > 256 KiB file rejected.
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", "does-not-exist.md"],
            environment: [:]
        ))
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", tempDir.path],
            environment: [:]
        ))

        let emptyURL = tempDir.appendingPathComponent("empty.md")
        try "   \n  ".write(to: emptyURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", emptyURL.path],
            environment: [:]
        ))

        let badUTF8URL = tempDir.appendingPathComponent("bad.bin")
        try Data([0xFF, 0xFE, 0x80]).write(to: badUTF8URL)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", badUTF8URL.path],
            environment: [:]
        ))

        let hugeURL = tempDir.appendingPathComponent("huge.md")
        try Data(repeating: UInt8(ascii: "x"), count: 256 * 1024 + 1).write(to: hugeURL)
        XCTAssertThrowsError(try ControlCLIParser.parse(
            ["feishu", "send", "--content-file", hugeURL.path],
            environment: [:]
        ))
    }

    @MainActor
    func testLongBodyChunkingPreservesCodeFencesAndStaysWithinFeishuLimits() async throws {
        // 1. Unit test code-fence balancing across split boundary.
        let fencedBody = """
        Intro line.

        ```swift
        let alpha = 1111111111111111
        let beta = 2222222222222222
        let gamma = 3333333333333333
        let delta = 4444444444444444
        ```

        Outro line.
        """
        let fencedChunks = FeishuProactiveSendService.splitBodyForDelivery(
            fencedBody,
            maxChunkUTF8Bytes: 85,
            preserveCodeFences: true
        )
        XCTAssertGreaterThan(fencedChunks.count, 1)
        for chunk in fencedChunks {
            let fenceCount = chunk.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count
            XCTAssertEqual(fenceCount % 2, 0, "Each chunk must have balanced code fences:\n\(chunk)")
        }
        XCTAssertTrue(fencedChunks.first?.contains("Intro line.") == true)
        XCTAssertTrue(fencedChunks.last?.contains("Outro line.") == true)

        // 2. Card mode sequential delivery for a 55 KB Markdown report.
        let messaging = FeishuSendAndAttachmentsTests.RecordingFeishuMessaging()
        let coordinator = FeishuBridgeCoordinator(defaults: defaults, messaging: messaging, modelsProvider: { [] })
        defer { coordinator.stop() }
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_chunk"
        prefs.appSecret = "sec_chunk"
        prefs.ownerOpenID = "ou_owner"
        prefs.targetID = "ou_owner"
        coordinator.setPreferences(prefs)

        let paneID = UUID()
        coordinator.topicStore.setBinding(
            makeTopicBinding(paneID: paneID, rootMessageID: "om_topic_root", chatID: "oc_sched", layout: .topic),
            for: paneID
        )

        let longMarkdown = (1...240).map { idx in
            "## Section \(idx)\n" + String(repeating: "这是一段包含中文和 Markdown 的长报告内容。", count: 4)
        }.joined(separator: "\n\n")
        XCTAssertGreaterThan(longMarkdown.utf8.count, 40_000)

        let cardResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string(longMarkdown),
                "title": .string("Long Report"),
                "mentions": .array([.string("ou_owner")])
            ],
            paneID: paneID,
            coordinator: coordinator
        )
        let cardIDs = try XCTUnwrap(cardResp["message_ids"] as? [String])
        XCTAssertGreaterThanOrEqual(cardIDs.count, 3)
        XCTAssertEqual(messaging.repliedCards.count, cardIDs.count)
        for (idx, sent) in messaging.repliedCards.enumerated() {
            XCTAssertEqual(sent.messageID, "om_topic_root")
            XCTAssertTrue(sent.inThread)
            XCTAssertLessThanOrEqual(
                sent.data.count,
                FeishuStreamingCardBuilder.maxEncodedCardBytes,
                "Card chunk \(idx + 1) exceeded 29,500 B limit: \(sent.data.count)"
            )
            let raw = String(decoding: sent.data, as: UTF8.self)
            XCTAssertTrue(raw.contains("Long Report (\(idx + 1)/\(cardIDs.count))"), raw)
            if idx == 0 {
                XCTAssertTrue(raw.contains("ou_owner"), "First chunk should carry mentions")
            } else {
                XCTAssertFalse(raw.contains("ou_owner"), "Only first chunk should carry mentions")
            }
        }
        // Verify ordering: Section 1 is in chunk 1 and Section 240 is in the final chunk.
        XCTAssertTrue(String(decoding: messaging.repliedCards.first!.data, as: UTF8.self).contains("Section 1"))
        XCTAssertTrue(String(decoding: messaging.repliedCards.last!.data, as: UTF8.self).contains("Section 240"))

        // 3. Pathological heavy-escaping card (dense quotes) still stays <= 29,500 B per card.
        let denseQuotes = String(repeating: "\"", count: 22_000)
        let denseCards = try FeishuProactiveSendService.buildProactiveCardChunks(title: "Quotes", markdown: denseQuotes)
        XCTAssertGreaterThan(denseCards.count, 1)
        for card in denseCards {
            XCTAssertLessThanOrEqual(card.count, FeishuStreamingCardBuilder.maxEncodedCardBytes)
        }

        // 4. Plain-text mode (`--text`) splits sequentially into chunks <= maxTextMessageChunkBytes.
        let longText = (1...300).map { "Line \($0): " + String(repeating: "abcdef0123456789", count: 10) }.joined(separator: "\n")
        XCTAssertGreaterThan(longText.utf8.count, 45_000)
        let textResp = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string(longText),
                "mode": .string("text"),
                "chat_id": .string("oc_text_target")
            ],
            paneID: nil,
            coordinator: coordinator
        )
        let textIDs = try XCTUnwrap(textResp["message_ids"] as? [String])
        XCTAssertGreaterThanOrEqual(textIDs.count, 3)
        XCTAssertEqual(messaging.sentTexts.count, textIDs.count)
        for sent in messaging.sentTexts {
            XCTAssertLessThanOrEqual(sent.text.utf8.count, FeishuProactiveSendService.maxTextMessageChunkBytes)
            XCTAssertEqual(sent.receiveID, "oc_text_target")
        }
        XCTAssertTrue(messaging.sentTexts.first!.text.contains("Line 1:"))
        XCTAssertTrue(messaging.sentTexts.last!.text.contains("Line 300:"))
    }

    // MARK: - 11. Legacy JSON Backward Compatibility

    func testLegacyFeishuTopicBindingJSONDecodesWithoutScheduledFields() throws {
        let paneID = UUID()
        let legacyJSON = """
        {
          "paneID": "\(paneID.uuidString)",
          "blockID": "block:\(paneID.uuidString.lowercased())",
          "rootMessageID": "om_legacy_root",
          "streamingMessageID": "om_legacy_seg",
          "workspaceName": "LegacyWS",
          "tabTitle": "Claude",
          "agentName": "Claude Code",
          "displayPath": "/tmp",
          "activityState": "idle",
          "lastSignature": "",
          "lastUpdatedAt": 0,
          "chatID": "oc_legacy_group",
          "chatType": "group"
        }
        """
        let decoded = try JSONDecoder().decode(FeishuTopicBinding.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.paneID, paneID)
        XCTAssertEqual(decoded.rootMessageID, "om_legacy_root")
        XCTAssertNil(decoded.scheduledTaskID)
        XCTAssertNil(decoded.customTopicTitle)
        XCTAssertFalse(decoded.isScheduledTaskTopic)
    }
}
