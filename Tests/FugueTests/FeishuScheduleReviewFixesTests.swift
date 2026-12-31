import AppKit
import Foundation
import FugueCodingAgents
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuScheduleReviewFixesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        Localization.shared.set(.english)
        suiteName = TestDefaults.name("fugue.tests.feishu.schedule.p9.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-schedule-p9-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        Localization.shared.set(.english)
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func shanghaiDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 9, _ minute: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func basePrefs(
        ownerOpenID: String = "ou_owner_p9",
        groupLayout: FeishuSessionLayout = .flat
    ) -> FeishuBridgePreferences {
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_p9"
        prefs.appSecret = "sec_p9"
        prefs.ownerOpenID = ownerOpenID
        prefs.targetID = ownerOpenID
        prefs.receiveIDType = .openID
        prefs.allowInboundControl = true
        prefs.groupSessionLayout = groupLayout
        prefs.groupMentionFree = true
        return prefs
    }

    private func makeTopicBinding(
        paneID: UUID = UUID(),
        rootMessageID: String = "om_root_p9",
        chatID: String? = "oc_chat_p9",
        chatType: String? = "group",
        layout: FeishuSessionLayout = .topic,
        activityState: FeishuAgentActivityState = .working,
        scheduledTaskID: String? = nil
    ) -> FeishuTopicBinding {
        var binding = FeishuTopicBinding(
            paneID: paneID,
            blockID: "block:\(paneID.uuidString.lowercased())",
            rootMessageID: rootMessageID,
            streamingMessageID: "om_seg_p9",
            workspaceName: "DemoWS",
            tabTitle: "Claude Code",
            agentName: "Claude Code",
            displayPath: "/tmp",
            activityState: activityState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            chatID: chatID,
            chatType: chatType,
            scheduledTaskID: scheduledTaskID
        )
        binding.recordRootThread(messageID: rootMessageID, chatID: chatID, chatType: chatType, layout: layout)
        return binding
    }

    private final class NoOpTransport: FeishuLongConnectionTransport, @unchecked Sendable {
        var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
        var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
        func start(preferences: FeishuBridgePreferences) {}
        func stop() {}
    }

    @MainActor
    private func makeCoordinatorHarness(
        prefs: FeishuBridgePreferences,
        modelsProvider: @escaping () -> [WorkspaceModel] = { [] },
        messaging: FeishuBridgeMessaging = MockFeishuMessaging()
    ) -> FeishuBridgeCoordinator {
        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            transport: NoOpTransport(),
            modelsProvider: modelsProvider
        )
        coordinator.botDisplayName = "Fugue"
        coordinator.botOpenID = "ou_bot_p9"
        coordinator.terminalCaptureProvider = { _ in "Ready" }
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
        return coordinator
    }

    private func firstMarkdownContent(in cardData: Data) throws -> String {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cardData) as? [String: Any])
        let body = try XCTUnwrap(obj["body"] as? [String: Any])
        let elements = try XCTUnwrap(body["elements"] as? [[String: Any]])
        let first = try XCTUnwrap(elements.first)
        return try XCTUnwrap(first["content"] as? String)
    }

    private final class FailingChunkMessaging: FeishuBridgeMessaging, @unchecked Sendable {
        var failOnCardAttempt: Int? = nil
        var failOnTextAttempt: Int? = nil
        var cardAttemptCount = 0
        var textAttemptCount = 0
        var postedCardIDs: [String] = []
        var sentTextIDs: [String] = []

        func validateCredentials(preferences: FeishuBridgePreferences) async throws {}

        func postCard(
            cardData: Data,
            preferences: FeishuBridgePreferences,
            receiveIDOverride: String?,
            receiveIDTypeOverride: String?
        ) async throws -> String {
            cardAttemptCount += 1
            if let failAt = failOnCardAttempt, cardAttemptCount == failAt {
                throw FeishuBridgeError.apiError(99991400, "simulated card chunk failure")
            }
            let id = "om_chunk_card_\(cardAttemptCount)"
            postedCardIDs.append(id)
            return id
        }

        func replyCardInThread(rootMessageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws -> String {
            try await postCard(cardData: cardData, preferences: preferences, receiveIDOverride: nil, receiveIDTypeOverride: nil)
        }

        func replyCard(messageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            try await postCard(cardData: cardData, preferences: preferences, receiveIDOverride: nil, receiveIDTypeOverride: nil)
        }

        func patchCard(messageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws {}

        func replyText(rootMessageID: String, text: String, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            try await sendTextMessage(text: text, receiveID: "", receiveIDType: "", replyToMessageID: rootMessageID, inThread: inThread, preferences: preferences)
        }

        func sendTextMessage(
            text: String,
            receiveID: String,
            receiveIDType: String,
            replyToMessageID: String?,
            inThread: Bool,
            preferences: FeishuBridgePreferences
        ) async throws -> String {
            textAttemptCount += 1
            if let failAt = failOnTextAttempt, textAttemptCount == failAt {
                throw FeishuBridgeError.apiError(99991400, "simulated text chunk failure")
            }
            let id = "om_chunk_txt_\(textAttemptCount)"
            sentTextIDs.append(id)
            return id
        }
    }

    // MARK: - Chunked Send Midway Failure Reports Partial Progress & Message IDs

    @MainActor
    func testF8ChunkedSendMidwayFailureReportsPartialCountMessageIDsAndRetryWarning() async throws {
        // Generate a body that splits into 3 chunks in both card mode (~20KB budget) and text mode (~20KB budget).
        let paragraph = String(repeating: "Line of report data with useful metrics and details.\n", count: 40)
        let threeChunkBody = Array(repeating: paragraph, count: 24).joined(separator: "\n\n")
        let cardChunks = try FeishuProactiveSendService.buildProactiveCardChunks(title: "Long Report", markdown: threeChunkBody)
        let textChunks = FeishuProactiveSendService.splitBodyForDelivery(
            threeChunkBody,
            maxChunkUTF8Bytes: FeishuProactiveSendService.maxTextMessageChunkBytes,
            preserveCodeFences: false
        )
        XCTAssertGreaterThanOrEqual(cardChunks.count, 3, "Fixture must produce >= 3 card chunks")
        XCTAssertGreaterThanOrEqual(textChunks.count, 3, "Fixture must produce >= 3 text chunks")

        // 1. Card mode: chunk 3 fails after chunks 1 & 2 succeed.
        let cardMessaging = FailingChunkMessaging()
        cardMessaging.failOnCardAttempt = 3
        let cardCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: cardMessaging)
        defer { cardCoordinator.stop() }

        var capturedCardFailure: LocalControlFailure?
        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "title": .string("Long Report"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: cardCoordinator
            )
            XCTFail("Expected chunk 3 send failure")
        } catch let failure as LocalControlFailure {
            capturedCardFailure = failure
            XCTAssertEqual(cardMessaging.postedCardIDs, ["om_chunk_card_1", "om_chunk_card_2"])
            XCTAssertTrue(failure.message.contains("2/\(cardChunks.count)"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_card_1"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_card_2"), failure.message)
            XCTAssertTrue(
                failure.message.lowercased().contains("do not retry") || failure.message.contains("不要整段重试"),
                failure.message
            )
            XCTAssertEqual(failure.details?["partial_send"], .bool(true))
            XCTAssertEqual(failure.details?["sent_chunks"], .number(2))
            XCTAssertEqual(failure.details?["total_chunks"], .number(Double(cardChunks.count)))
            XCTAssertEqual(failure.details?["failed_chunk"], .number(3))
            XCTAssertEqual(
                failure.details?["sent_message_ids"],
                .array([.string("om_chunk_card_1"), .string("om_chunk_card_2")])
            )
        }

        // 2. Wire serialization -> UnixLineControlClient decoding -> `--json` CLI formatting & exit code 1.
        let cardFailure = try XCTUnwrap(capturedCardFailure)
        let wireReply = LocalControlServer.errorReplyPayload(for: cardFailure)
        var wireWithProtocol = wireReply
        wireWithProtocol["protocol"] = ControlProtocolConstants.protocolVersion
        let wireData = try JSONSerialization.data(withJSONObject: wireWithProtocol)

        XCTAssertThrowsError(try UnixLineControlClient.parseResponse(wireData)) { err in
            guard let decoded = err as? LocalControlFailure else {
                return XCTFail("Expected LocalControlFailure, got \(err)")
            }
            XCTAssertEqual(decoded.message, cardFailure.message)
            XCTAssertEqual(decoded.details?["sent_chunks"], .number(2))
            XCTAssertEqual(decoded.details?["total_chunks"], .number(Double(cardChunks.count)))
            XCTAssertEqual(decoded.details?["failed_chunk"], .number(3))
            XCTAssertEqual(
                decoded.details?["sent_message_ids"],
                .array([.string("om_chunk_card_1"), .string("om_chunk_card_2")])
            )
        }

        let errorJSONData = try XCTUnwrap(ControlCLIRunner.formatErrorJSON(for: cardFailure))
        let errorJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: errorJSONData) as? [String: Any])
        XCTAssertEqual(errorJSON["ok"] as? Bool, false)
        XCTAssertEqual(errorJSON["partial_send"] as? Bool, true)
        XCTAssertEqual((errorJSON["sent_chunks"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((errorJSON["total_chunks"] as? NSNumber)?.intValue, cardChunks.count)
        XCTAssertEqual((errorJSON["failed_chunk"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual(errorJSON["sent_message_ids"] as? [String], ["om_chunk_card_1", "om_chunk_card_2"])
        XCTAssertEqual(errorJSON["message_ids"] as? [String], ["om_chunk_card_1", "om_chunk_card_2"])
        XCTAssertNotNil(errorJSON["retry_warning"] as? String)
        let jsonErrMsg = try XCTUnwrap(errorJSON["error"] as? String)
        XCTAssertTrue(jsonErrMsg.contains("2/\(cardChunks.count)"), jsonErrMsg)
        XCTAssertTrue(jsonErrMsg.contains("om_chunk_card_1"), jsonErrMsg)

        // End-to-end socket + ControlCLIRunner exit code verification (must exit non-zero).
        let sockDir = URL(fileURLWithPath: "/tmp/fugue-p9-f8-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("app.sock").path
        let socketServer = try UnixLineControlServer(
            path: sockPath,
            queueLabel: "fugue.test.f8",
            protocolVersion: ControlProtocolConstants.protocolVersion,
            maximumRequest: UnixLineControlClient.maximumRequest,
            maximumResponse: UnixLineControlClient.maximumResponse,
            maxConcurrentClients: 2,
            onErrorReplyOnEOF: true
        ) { _, _, complete in
            complete(.reply(LocalControlServer.errorReplyPayload(for: cardFailure)))
        }
        socketServer.start()
        defer { socketServer.stop() }

        let cliExitCode = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let code = ControlCLIRunner.run(
                    rawArguments: ["feishu", "send", "--socket", sockPath, "--chat", "oc_target_f8", "--json", "test"],
                    environment: [:]
                )
                continuation.resume(returning: code)
            }
        }
        XCTAssertEqual(cliExitCode, 1, "Partial send failure in --json mode must exit with non-zero status")

        let cliTextExitCode = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let code = ControlCLIRunner.run(
                    rawArguments: ["feishu", "send", "--socket", sockPath, "--chat", "oc_target_f8", "test"],
                    environment: [:]
                )
                continuation.resume(returning: code)
            }
        }
        XCTAssertEqual(cliTextExitCode, 1, "Partial send failure in text mode must exit with non-zero status")

        // 3. Text mode: chunk 2 fails after chunk 1 succeeds.
        let textMessaging = FailingChunkMessaging()
        textMessaging.failOnTextAttempt = 2
        let textCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: textMessaging)
        defer { textCoordinator.stop() }

        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "mode": .string("text"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: textCoordinator
            )
            XCTFail("Expected text chunk 2 send failure")
        } catch let failure as LocalControlFailure {
            XCTAssertEqual(textMessaging.sentTextIDs, ["om_chunk_txt_1"])
            XCTAssertTrue(failure.message.contains("1/\(textChunks.count)"), failure.message)
            XCTAssertTrue(failure.message.contains("om_chunk_txt_1"), failure.message)
            XCTAssertTrue(
                failure.message.lowercased().contains("do not retry") || failure.message.contains("不要整段重试"),
                failure.message
            )
        }

        // 3. First chunk failure (0 chunks sent) must NOT falsely claim partial delivery.
        let firstFailMessaging = FailingChunkMessaging()
        firstFailMessaging.failOnCardAttempt = 1
        let firstFailCoordinator = makeCoordinatorHarness(prefs: basePrefs(), messaging: firstFailMessaging)
        defer { firstFailCoordinator.stop() }
        do {
            _ = try await FeishuProactiveSendService.handle(
                subcommand: "send",
                args: [
                    "text": .string(threeChunkBody),
                    "title": .string("Long Report"),
                    "chat_id": .string("oc_target_f8")
                ],
                paneID: nil,
                coordinator: firstFailCoordinator
            )
            XCTFail("Expected chunk 1 send failure")
        } catch {
            XCTAssertTrue(firstFailMessaging.postedCardIDs.isEmpty)
            XCTAssertFalse(error.localizedDescription.lowercased().contains("do not retry"), error.localizedDescription)
        }
    }
}
