import Foundation
import FugueConfigurationValue
import FugueControlProtocol
import XCTest
@testable import Fugue
import FugueTestDefaults

final class FeishuSendAndAttachmentsTests: XCTestCase {

    // MARK: - Custom Messaging Test Double

    final class RecordingFeishuMessaging: FeishuBridgeMessaging, @unchecked Sendable {
        var postedCards: [(id: String, data: Data, receiveID: String, receiveType: String)] = []
        var repliedCards: [(id: String, messageID: String, inThread: Bool, data: Data)] = []
        var sentTexts: [(id: String, text: String, receiveID: String, receiveType: String, replyTo: String?, inThread: Bool)] = []
        var uploadedImages: [URL] = []
        var uploadedFiles: [(url: URL, fileType: String?)] = []
        var sentImages: [(id: String, imageKey: String, receiveID: String, receiveType: String, replyTo: String?, inThread: Bool)] = []
        var sentFiles: [(id: String, fileKey: String, receiveID: String, receiveType: String, replyTo: String?, inThread: Bool)] = []
        var downloadedFiles: [(messageID: String, fileKey: String, fileName: String?, kind: FeishuInboundAttachmentKind)] = []
        var chatsToReturn: [FeishuDiscoveredChat] = []
        var fileDownloadHandler: ((String, String, String?, FeishuInboundAttachmentKind, Int?) async throws -> FeishuDownloadedAttachment)?

        private var seq = 0
        private func nextID(_ prefix: String) -> String {
            seq += 1
            return "\(prefix)_\(seq)"
        }

        func validateCredentials(preferences: FeishuBridgePreferences) async throws {}

        func postCard(cardData: Data, preferences: FeishuBridgePreferences, receiveIDOverride: String?, receiveIDTypeOverride: String?) async throws -> String {
            let id = nextID("om_card")
            postedCards.append((id, cardData, receiveIDOverride ?? preferences.trimmedTargetID, receiveIDTypeOverride ?? preferences.effectiveReceiveIDType.rawValue))
            return id
        }

        func replyCardInThread(rootMessageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws -> String {
            try await replyCard(messageID: rootMessageID, cardData: cardData, inThread: true, preferences: preferences)
        }

        func replyCard(messageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            let id = nextID("om_rcard")
            repliedCards.append((id, messageID, inThread, cardData))
            return id
        }

        func patchCard(messageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws {}

        func replyText(rootMessageID: String, text: String, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            try await sendTextMessage(text: text, receiveID: "", receiveIDType: "", replyToMessageID: rootMessageID, inThread: inThread, preferences: preferences)
        }

        func sendTextMessage(text: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            let id = nextID("om_txt")
            sentTexts.append((id, text, receiveID, receiveIDType, replyToMessageID, inThread))
            return id
        }

        func uploadImage(fileURL: URL, preferences: FeishuBridgePreferences) async throws -> String {
            uploadedImages.append(fileURL)
            return "img_v3_\(uploadedImages.count)"
        }

        func uploadFile(fileURL: URL, fileType: String?, preferences: FeishuBridgePreferences) async throws -> String {
            uploadedFiles.append((fileURL, fileType))
            return "file_v3_\(uploadedFiles.count)"
        }

        func sendImageMessage(imageKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            let id = nextID("om_img")
            sentImages.append((id, imageKey, receiveID, receiveIDType, replyToMessageID, inThread))
            return id
        }

        func sendFileMessage(fileKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
            let id = nextID("om_file")
            sentFiles.append((id, fileKey, receiveID, receiveIDType, replyToMessageID, inThread))
            return id
        }

        func listChats(preferences: FeishuBridgePreferences, limit: Int) async throws -> [FeishuDiscoveredChat] {
            chatsToReturn
        }

        func downloadMessageFile(
            messageID: String,
            fileKey: String,
            fileName: String?,
            kind: FeishuInboundAttachmentKind,
            durationMs: Int?,
            preferences: FeishuBridgePreferences
        ) async throws -> FeishuDownloadedAttachment {
            downloadedFiles.append((messageID, fileKey, fileName, kind))
            if let handler = fileDownloadHandler {
                return try await handler(messageID, fileKey, fileName, kind, durationMs)
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(fileKey)-\(fileName ?? "voice.opus")")
            try Data("sample".utf8).write(to: url)
            return FeishuDownloadedAttachment(
                url: url,
                fileName: fileName ?? "voice.opus",
                contentType: kind == .audio ? "audio/ogg" : "application/pdf",
                byteCount: 6,
                kind: kind,
                durationMs: durationMs
            )
        }
    }

    // MARK: - Inbound File & Audio Parsing

    func testInboundParserParsesFileAudioAndMergeForwardAttachments() throws {
        let filePayload = try JSONSerialization.data(withJSONObject: [
            "header": ["event_type": "im.message.receive_v1", "event_id": "evt_file_1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_owner"]],
                "message": [
                    "message_id": "om_file_1",
                    "root_id": "om_root_1",
                    "chat_id": "oc_chat_1",
                    "chat_type": "p2p",
                    "message_type": "file",
                    "content": #"{"file_key":"file_v3_abc","file_name":"quarterly-report.pdf"}"#
                ]
            ]
        ])
        guard case .message(let fileMsg)? = FeishuInboundParser.parse(payload: filePayload) else {
            return XCTFail("Expected parsed file message")
        }
        XCTAssertEqual(fileMsg.msgType, "file")
        XCTAssertEqual(fileMsg.fileAttachments.count, 1)
        XCTAssertEqual(fileMsg.fileAttachments[0].fileKey, "file_v3_abc")
        XCTAssertEqual(fileMsg.fileAttachments[0].fileName, "quarterly-report.pdf")
        XCTAssertEqual(fileMsg.fileAttachments[0].kind, .file)

        let audioPayload = try JSONSerialization.data(withJSONObject: [
            "header": ["event_type": "im.message.receive_v1", "event_id": "evt_audio_1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_owner"]],
                "message": [
                    "message_id": "om_audio_1",
                    "chat_id": "oc_chat_1",
                    "chat_type": "p2p",
                    "message_type": "audio",
                    "content": #"{"file_key":"file_v3_voice","duration":3400}"#
                ]
            ]
        ])
        guard case .message(let audioMsg)? = FeishuInboundParser.parse(payload: audioPayload) else {
            return XCTFail("Expected parsed audio message")
        }
        XCTAssertEqual(audioMsg.msgType, "audio")
        XCTAssertEqual(audioMsg.fileAttachments.count, 1)
        XCTAssertEqual(audioMsg.fileAttachments[0].kind, .audio)
        XCTAssertEqual(audioMsg.fileAttachments[0].durationMs, 3400)

        let snapshot = try XCTUnwrap(FeishuInboundParser.extractSnapshotFromMessageItems([
            ["message_id": "om_fwd", "msg_type": "merge_forward", "body": ["content": #"{"text":"合并转发消息"}"#]],
            ["message_id": "om_child_1", "msg_type": "text", "body": ["content": #"{"text":"See attached spec"}"#]],
            ["message_id": "om_child_2", "msg_type": "file", "body": ["content": #"{"file_key":"file_spec","file_name":"spec.md"}"#]]
        ], rootMessageID: "om_fwd"))
        XCTAssertEqual(snapshot.extractedText, "See attached spec")
        XCTAssertEqual(snapshot.fileAttachments.count, 1)
        XCTAssertEqual(snapshot.fileAttachments[0].messageID, "om_child_2")
        XCTAssertEqual(snapshot.fileAttachments[0].fileName, "spec.md")
    }

    func testAttachmentSanitizerAndUploadFileTypeInference() {
        XCTAssertEqual(
            FeishuInboundAttachmentDownloader.sanitizedFileName(
                preferred: "../../secret/report:2026.pdf",
                contentType: "application/pdf",
                kind: .file
            ),
            "report_2026.pdf"
        )
        XCTAssertEqual(
            FeishuInboundAttachmentDownloader.sanitizedFileName(
                preferred: nil,
                contentType: "audio/ogg",
                kind: .audio
            ),
            "voice.opus"
        )
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.pdf")), "pdf")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.docx")), "doc")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.xlsx")), "xls")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.pptx")), "ppt")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.opus")), "opus")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.mp4")), "mp4")
        XCTAssertEqual(FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: URL(fileURLWithPath: "/tmp/a.zip")), "stream")
    }

    // MARK: - Inbound Attachment Delivery & Security Boundary

    @MainActor
    func testOwnerInboundFileAndAudioDeliverToBoundPaneAndGuestBlockedBeforeDownload() async throws {
        let suite = TestDefaults.name("fugue.tests.feishu.attach.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let messaging = RecordingFeishuMessaging()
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
            messaging: messaging,
            modelsProvider: { [model] }
        )
        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_attach"
        prefs.appSecret = "sec_attach"
        prefs.targetID = "ou_owner_attach"
        prefs.ownerOpenID = "ou_owner_attach"
        prefs.allowInboundControl = true
        coordinator.setPreferences(prefs)

        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)

        // Unauthorized guest sends a file -> blocked BEFORE any download happens.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_guest_file",
            messageID: "om_guest_file",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_shared",
            chatType: "group",
            senderOpenID: "ou_untrusted_guest",
            text: "",
            msgType: "file",
            fileAttachments: [FeishuFileReference(messageID: "om_guest_file", fileKey: "file_secret", fileName: "secret.txt", kind: .file)]
        )))
        XCTAssertTrue(messaging.downloadedFiles.isEmpty, "L0 guest must be blocked before downloading attachments")
        XCTAssertTrue(deliveredPrompts.isEmpty)

        // Owner sends a PDF file inside the bound thread -> downloaded & delivered to pane.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_file",
            messageID: "om_owner_file",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_dm",
            chatType: "p2p",
            senderOpenID: "ou_owner_attach",
            text: "",
            msgType: "file",
            fileAttachments: [FeishuFileReference(messageID: "om_owner_file", fileKey: "file_pdf_1", fileName: "design.pdf", kind: .file)]
        )))
        XCTAssertEqual(messaging.downloadedFiles.count, 1)
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertTrue(deliveredPrompts[0].contains("[Attached file (design.pdf):"), deliveredPrompts[0])

        // Owner sends an audio voice note -> delivered with duration label.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_owner_audio",
            messageID: "om_owner_audio",
            rootID: binding.rootMessageID,
            parentID: binding.rootMessageID,
            chatID: "oc_dm",
            chatType: "p2p",
            senderOpenID: "ou_owner_attach",
            text: "",
            msgType: "audio",
            fileAttachments: [FeishuFileReference(messageID: "om_owner_audio", fileKey: "file_aud_1", fileName: nil, kind: .audio, durationMs: 4200)]
        )))
        XCTAssertEqual(messaging.downloadedFiles.count, 2)
        XCTAssertEqual(deliveredPrompts.count, 2)
        XCTAssertTrue(deliveredPrompts[1].contains("[Attached audio (4.2s):"), deliveredPrompts[1])
    }

    // MARK: - Proactive Send Routing, Cross-Chat Safety & Attachments

    @MainActor
    func testProactiveSendRoutesBoundThreadTopLevelAndCrossChatSafelyWithMedia() async throws {
        let suite = TestDefaults.name("fugue.tests.feishu.send.\(UUID().uuidString)")
        let defaults = TestDefaults.suite(suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-send-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imgURL = tempDir.appendingPathComponent("chart.png")
        let pdfURL = tempDir.appendingPathComponent("summary.pdf")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data("%PDF-1.4\n".utf8).write(to: pdfURL)

        let messaging = RecordingFeishuMessaging()
        messaging.chatsToReturn = [
            FeishuDiscoveredChat(id: "oc_origin_group", name: "Origin Group"),
            FeishuDiscoveredChat(id: "oc_target_group", name: "Digest Group")
        ]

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
            messaging: messaging,
            modelsProvider: { [model] }
        )
        var prefs = FeishuBridgePreferences.standard
        prefs.enabled = true
        prefs.appID = "cli_send"
        prefs.appSecret = "sec_send"
        prefs.targetID = "oc_origin_group"
        prefs.receiveIDType = .chatID
        prefs.ownerOpenID = "ou_owner_send"
        coordinator.setPreferences(prefs)

        let rawBinding = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let binding = try XCTUnwrap(rawBinding)
        let initialReplyCount = messaging.repliedCards.count

        // 1. Default send from inside bound pane replies inside that pane's topic thread.
        let threadRes = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string("Daily summary ready"),
                "title": .string("Status"),
                "mentions": .array([.string("ou_owner_send")])
            ],
            paneID: pane.id,
            coordinator: coordinator
        )
        XCTAssertEqual(threadRes["delivery"] as? String, "thread")
        XCTAssertEqual(threadRes["reply_to"] as? String, binding.rootMessageID)
        XCTAssertEqual(messaging.repliedCards.count, initialReplyCount + 1)
        XCTAssertEqual(messaging.repliedCards.last?.messageID, binding.rootMessageID)
        XCTAssertEqual(messaging.repliedCards.last?.inThread, true)

        // 2. Cross-chat send with --chat oc_target_group --top-level --no-quote + image + file
        // MUST post top-level to oc_target_group and NEVER reply to binding.rootMessageID!
        let crossRes = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string("Morning AI News Digest"),
                "title": .string("AI Daily"),
                "chat_id": .string("oc_target_group"),
                "top_level": .bool(true),
                "no_quote": .bool(true),
                "images": .array([.string(imgURL.path)]),
                "files": .array([.string(pdfURL.path)])
            ],
            paneID: pane.id,
            coordinator: coordinator
        )
        XCTAssertEqual(crossRes["delivery"] as? String, "top_level")
        XCTAssertEqual(crossRes["receive_id"] as? String, "oc_target_group")
        XCTAssertEqual((crossRes["message_ids"] as? [String])?.count, 3)
        XCTAssertEqual(messaging.postedCards.last?.receiveID, "oc_target_group")
        XCTAssertEqual(messaging.uploadedImages.count, 1)
        XCTAssertEqual(messaging.uploadedFiles.count, 1)
        XCTAssertEqual(messaging.sentImages.last?.receiveID, "oc_target_group")
        XCTAssertNil(messaging.sentImages.last?.replyTo)
        XCTAssertEqual(messaging.sentFiles.last?.receiveID, "oc_target_group")
        XCTAssertNil(messaging.sentFiles.last?.replyTo)

        // 3. Plain text mode to explicit --open-id.
        let dmRes = try await FeishuProactiveSendService.handle(
            subcommand: "send",
            args: [
                "text": .string("Ping"),
                "mode": .string("text"),
                "open_id": .string("ou_peer_1")
            ],
            paneID: pane.id,
            coordinator: coordinator
        )
        XCTAssertEqual(dmRes["mode"] as? String, "text")
        XCTAssertEqual(messaging.sentTexts.last?.receiveID, "ou_peer_1")
        XCTAssertEqual(messaging.sentTexts.last?.receiveType, "open_id")

        // 4. chats & status subcommands.
        let chatsRes = try await FeishuProactiveSendService.handle(subcommand: "chats", args: [:], paneID: pane.id, coordinator: coordinator)
        XCTAssertEqual(chatsRes["count"] as? Int, 2)
        let statusRes = try await FeishuProactiveSendService.handle(subcommand: "status", args: [:], paneID: pane.id, coordinator: coordinator)
        XCTAssertEqual(statusRes["enabled"] as? Bool, true)
        XCTAssertNotNil(statusRes["current_pane_topic"])
    }

    // MARK: - CLI Parsing & Formatting

    func testCLIFeishuSendChatsStatusParsingAndFormatting() throws {
        let env = [ControlProtocolConstants.paneEnvKey: "block:00000000-0000-0000-0000-000000000001"]
        let parsed = try ControlCLIParser.parse(
            [
                "feishu", "send", "Hello", "world",
                "--title", "Notice",
                "--chat", "oc_123",
                "--top-level", "--no-quote",
                "--mention", "ou_1",
                "--image", "chart.png",
                "--file", "/tmp/report.pdf",
                "--json"
            ],
            environment: env
        )
        XCTAssertEqual(parsed.request.op, "feishu")
        XCTAssertEqual(parsed.request.action, "send")
        XCTAssertEqual(parsed.request.block, "block:00000000-0000-0000-0000-000000000001")
        XCTAssertTrue(parsed.json)
        XCTAssertEqual(parsed.request.args?["text"], .string("Hello world"))
        XCTAssertEqual(parsed.request.args?["title"], .string("Notice"))
        XCTAssertEqual(parsed.request.args?["chat_id"], .string("oc_123"))
        XCTAssertEqual(parsed.request.args?["top_level"], .bool(true))
        XCTAssertEqual(parsed.request.args?["no_quote"], .bool(true))
        if case .array(let imgs)? = parsed.request.args?["images"], case .string(let imgPath) = imgs.first {
            XCTAssertTrue(imgPath.hasPrefix("/"), "Relative image path must be resolved to absolute path: \(imgPath)")
            XCTAssertTrue(imgPath.hasSuffix("/chart.png"))
        } else {
            XCTFail("Expected resolved image path")
        }

        // Stdin body fallback when text is omitted.
        let stdinParsed = try ControlCLIParser.parse(
            ["feishu", "send", "--chat", "oc_stdin"],
            environment: [:],
            stdinData: { Data("Piped markdown body".utf8) }
        )
        XCTAssertEqual(stdinParsed.request.args?["text"], .string("Piped markdown body"))

        // Formatting output.
        let formattedSend = ControlCLIFormatter.formatFeishu(
            ["delivery": "top_level", "receive_id": "oc_123", "message_ids": ["om_1", "om_2"]],
            subcommand: "send"
        )
        XCTAssertTrue(formattedSend.contains("Sent 2 messages (top_level -> oc_123)"), formattedSend)

        let formattedChats = ControlCLIFormatter.formatFeishu(
            ["chats": [["chat_id": "oc_1", "name": "Ops"]]],
            subcommand: "chats"
        )
        XCTAssertEqual(formattedChats, "oc_1  Ops")
    }
}
