import CTerminal
import Foundation
import XCTest
@testable import Fugue
import FugueTestDefaults

private final class FeishuImageStubURLProtocol: URLProtocol {
    struct StubResponse {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) -> StubResponse)?

    static func install(_ handler: @escaping (URLRequest) -> StubResponse) -> URLSession {
        lock.lock()
        self.handler = handler
        lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FeishuImageStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let stub = currentHandler(request)
        let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class FeishuInboundImageTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        suiteName = TestDefaults.name("FeishuInboundImageTests.\(UUID().uuidString)")
        defaults = TestDefaults.suite(suiteName)
        defaults.removeTestSuite(named: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FeishuInboundImageTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        FeishuImageStubURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
        defaults.removeTestSuite(named: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Parser & Snapshot Extraction

    func testInboundParserParsesStandaloneImageAndPostImages() throws {
        // 1. Standalone image message
        let imageEvent: [String: Any] = [
            "header": ["event_id": "evt_img_1", "event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_owner_1"]],
                "message": [
                    "message_id": "om_img_1",
                    "root_id": "om_root_1",
                    "parent_id": "om_root_1",
                    "chat_id": "oc_chat_1",
                    "chat_type": "p2p",
                    "message_type": "image",
                    "content": "{\"image_key\":\"img_v3_solo_001\"}"
                ]
            ]
        ]
        let parsedImage = FeishuInboundParser.parse(payload: try JSONSerialization.data(withJSONObject: imageEvent))
        guard case .message(let imgMsg) = parsedImage else {
            return XCTFail("Expected standalone image event to parse")
        }
        XCTAssertEqual(imgMsg.msgType, "image")
        XCTAssertEqual(imgMsg.text, "")
        XCTAssertEqual(imgMsg.imageKeys, ["img_v3_solo_001"])
        XCTAssertEqual(imgMsg.imageReferences, [FeishuImageReference(messageID: "om_img_1", imageKey: "img_v3_solo_001")])

        // 2. Post message with text + deduplicated multiple images
        let postContentObj: [String: Any] = [
            "title": "UI Bug",
            "content": [
                [
                    ["tag": "text", "text": "对比这两张截图"],
                    ["tag": "img", "image_key": "img_v3_post_1"]
                ],
                [
                    ["tag": "img", "image_key": "img_v3_post_2"],
                    ["tag": "img", "image_key": "img_v3_post_1"]
                ]
            ]
        ]
        let postContentStr = String(decoding: try JSONSerialization.data(withJSONObject: postContentObj), as: UTF8.self)
        let postEvent: [String: Any] = [
            "header": ["event_id": "evt_post_1", "event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_owner_1"]],
                "message": [
                    "message_id": "om_post_1",
                    "root_id": "om_root_1",
                    "chat_id": "oc_chat_1",
                    "chat_type": "group",
                    "message_type": "post",
                    "content": postContentStr
                ]
            ]
        ]
        let parsedPost = FeishuInboundParser.parse(payload: try JSONSerialization.data(withJSONObject: postEvent))
        guard case .message(let postMsg) = parsedPost else {
            return XCTFail("Expected post event with images to parse")
        }
        XCTAssertEqual(postMsg.text, "UI Bug\n对比这两张截图")
        XCTAssertEqual(postMsg.imageKeys, ["img_v3_post_1", "img_v3_post_2"])

        // 3. Localized image-only post (no text) prefers zh_cn deterministically
        let localizedPostObj: [String: Any] = [
            "en_us": [
                "content": [[["tag": "img", "image_key": "img_v3_en_only"]]]
            ],
            "zh_cn": [
                "content": [[["tag": "img", "image_key": "img_v3_zh_only"]]]
            ]
        ]
        let localizedStr = String(decoding: try JSONSerialization.data(withJSONObject: localizedPostObj), as: UTF8.self)
        let localizedEvent: [String: Any] = [
            "header": ["event_id": "evt_post_loc", "event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_owner_1"]],
                "message": [
                    "message_id": "om_post_loc",
                    "chat_id": "oc_chat_1",
                    "chat_type": "p2p",
                    "message_type": "post",
                    "content": localizedStr
                ]
            ]
        ]
        let parsedLocalized = FeishuInboundParser.parse(payload: try JSONSerialization.data(withJSONObject: localizedEvent))
        guard case .message(let locMsg) = parsedLocalized else {
            return XCTFail("Expected localized image-only post to parse")
        }
        XCTAssertEqual(locMsg.text, "")
        XCTAssertEqual(locMsg.imageKeys, ["img_v3_zh_only"])

        // 4. Bot-authored image messages must still be ignored
        let botImageEvent: [String: Any] = [
            "header": ["event_id": "evt_bot_img", "event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "app", "sender_id": ["open_id": "ou_bot"]],
                "message": [
                    "message_id": "om_bot_img",
                    "chat_id": "oc_chat_1",
                    "chat_type": "p2p",
                    "message_type": "image",
                    "content": "{\"image_key\":\"img_v3_bot\"}"
                ]
            ]
        ]
        XCTAssertNil(FeishuInboundParser.parse(payload: try JSONSerialization.data(withJSONObject: botImageEvent)))

        // 5. Snapshot extraction from merge_forward preserves child message_id + image_key
        let forwardItems: [[String: Any]] = [
            [
                "message_id": "om_fwd_root",
                "msg_type": "merge_forward",
                "body": ["content": "{\"text\":\"合并转发消息\"}"]
            ],
            [
                "message_id": "om_child_text",
                "msg_type": "text",
                "body": ["content": "{\"text\":\"现场日志如下\"}"]
            ],
            [
                "message_id": "om_child_img",
                "msg_type": "image",
                "body": ["content": "{\"image_key\":\"img_v3_child_1\"}"]
            ]
        ]
        let snapshot = try XCTUnwrap(FeishuInboundParser.extractSnapshotFromMessageItems(forwardItems, rootMessageID: "om_fwd_root"))
        XCTAssertEqual(snapshot.extractedText, "现场日志如下")
        XCTAssertEqual(snapshot.imageReferences, [
            FeishuImageReference(messageID: "om_child_img", imageKey: "img_v3_child_1")
        ])
    }

    func testMessageResourceEndpointStrictPercentEncoding() throws {
        let url = try FeishuEndpoint.messageResource(
            domain: .feishu,
            messageID: "om_1/../bad",
            fileKey: "img?foo=1#bar",
            type: "image"
        )
        XCTAssertEqual(
            url.absoluteString,
            "https://open.feishu.cn/open-apis/im/v1/messages/om_1%2F..%2Fbad/resources/img%3Ffoo%3D1%23bar?type=image"
        )
        XCTAssertThrowsError(try FeishuEndpoint.messageResource(domain: .feishu, messageID: " ", fileKey: "img_1"))
        XCTAssertThrowsError(try FeishuEndpoint.messageResource(domain: .feishu, messageID: "om_1", fileKey: ""))
    }

    // MARK: - Downloader & 401 Token Refresh

    func testImageDownloaderStreamsValidImageSetsPermissionsAndSweepsStaleFiles() async throws {
        let downloadDir = tempDir.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)

        let staleFile = downloadDir.appendingPathComponent("feishu-img-stale.png")
        try Data([0x89, 0x50]).write(to: staleFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-7200)],
            ofItemAtPath: staleFile.path
        )

        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        var capturedAuthHeader: String?
        let session = FeishuImageStubURLProtocol.install { req in
            capturedAuthHeader = req.value(forHTTPHeaderField: "Authorization")
            return .init(
                statusCode: 200,
                headers: ["Content-Type": "image/png; charset=binary"],
                body: pngBytes
            )
        }

        let downloader = FeishuInboundImageDownloader(
            session: session,
            directory: downloadDir,
            maxBytes: 1024,
            maxAge: 3600
        )
        let downloaded = try await downloader.download(
            url: URL(string: "https://open.feishu.cn/open-apis/im/v1/messages/om_1/resources/img_1?type=image")!,
            bearerToken: "tok_secret_123"
        )

        XCTAssertEqual(capturedAuthHeader, "Bearer tok_secret_123")
        XCTAssertEqual(downloaded.contentType, "image/png")
        XCTAssertEqual(downloaded.byteCount, pngBytes.count)
        XCTAssertEqual(downloaded.url.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: downloaded.url), pngBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path), "Stale files older than maxAge must be swept")

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: downloaded.url.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(fileMode & 0o777, 0o600)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: downloadDir.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirMode & 0o777, 0o700)
    }

    func testImageDownloaderRejectsNonImageOversizedAndHTTPFailuresWithoutLeavingTempFiles() async throws {
        let downloadDir = tempDir.appendingPathComponent("reject-tests", isDirectory: true)
        let resourceURL = URL(string: "https://open.feishu.cn/open-apis/im/v1/messages/om_1/resources/img_1?type=image")!

        // 1. Non-image Content-Type (e.g. JSON error returned with HTTP 200)
        do {
            let session = FeishuImageStubURLProtocol.install { _ in
                .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data("{\"code\":99991672}".utf8)
                )
            }
            let downloader = FeishuInboundImageDownloader(session: session, directory: downloadDir, maxBytes: 1024)
            _ = try await downloader.download(url: resourceURL, bearerToken: "tok")
            XCTFail("Expected unexpectedContentType error")
        } catch let error as FeishuImageDownloadError {
            XCTAssertEqual(error, .unexpectedContentType("application/json"))
        }

        // 2. Oversized streaming response cleans up partial file
        do {
            let session = FeishuImageStubURLProtocol.install { _ in
                .init(
                    statusCode: 200,
                    headers: ["Content-Type": "image/jpeg"],
                    body: Data(repeating: 0xAA, count: 64)
                )
            }
            let downloader = FeishuInboundImageDownloader(session: session, directory: downloadDir, maxBytes: 16)
            _ = try await downloader.download(url: resourceURL, bearerToken: "tok")
            XCTFail("Expected tooLarge error")
        } catch let error as FeishuImageDownloadError {
            XCTAssertEqual(error, .tooLarge(maxBytes: 16))
        }
        let leftoverAfterOversize = (try? FileManager.default.contentsOfDirectory(atPath: downloadDir.path)) ?? []
        XCTAssertTrue(leftoverAfterOversize.isEmpty, "Oversized download must not leave partial temp files behind")

        // 3. HTTP 403 surfaces im:resource permission hint
        do {
            let session = FeishuImageStubURLProtocol.install { _ in
                .init(statusCode: 403, headers: [:], body: Data())
            }
            let downloader = FeishuInboundImageDownloader(session: session, directory: downloadDir, maxBytes: 1024)
            _ = try await downloader.download(url: resourceURL, bearerToken: "tok")
            XCTFail("Expected httpStatus(403)")
        } catch let error as FeishuImageDownloadError {
            XCTAssertEqual(error, .httpStatus(403))
            XCTAssertTrue(error.localizedDescription.contains("im:resource"))
        }

        // 4. Empty body cleans up temp file
        do {
            let session = FeishuImageStubURLProtocol.install { _ in
                .init(statusCode: 200, headers: ["Content-Type": "image/webp"], body: Data())
            }
            let downloader = FeishuInboundImageDownloader(session: session, directory: downloadDir, maxBytes: 1024)
            _ = try await downloader.download(url: resourceURL, bearerToken: "tok")
            XCTFail("Expected emptyBody")
        } catch let error as FeishuImageDownloadError {
            XCTAssertEqual(error, .emptyBody)
        }
        let leftoverAfterEmpty = (try? FileManager.default.contentsOfDirectory(atPath: downloadDir.path)) ?? []
        XCTAssertTrue(leftoverAfterEmpty.isEmpty)
    }

    func testIMClientDownloadMessageImageRetriesOnceOn401() async throws {
        var tokenRequests = 0
        var resourceRequests = 0
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let session = FeishuImageStubURLProtocol.install { req in
            let path = req.url?.path ?? ""
            if path.contains("/tenant_access_token/") {
                tokenRequests += 1
                let token = tokenRequests == 1 ? "stale_tok" : "fresh_tok"
                let json = try! JSONSerialization.data(withJSONObject: [
                    "code": 0,
                    "tenant_access_token": token,
                    "expire": 7200
                ])
                return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: json)
            }
            resourceRequests += 1
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer stale_tok" {
                return .init(statusCode: 401, headers: [:], body: Data())
            }
            return .init(statusCode: 200, headers: ["Content-Type": "image/jpeg"], body: jpegBytes)
        }

        let auth = FeishuAuthClient(session: session)
        let downloader = FeishuInboundImageDownloader(
            session: session,
            directory: tempDir.appendingPathComponent("client-retry", isDirectory: true)
        )
        let client = FeishuIMClient(auth: auth, session: session, imageDownloader: downloader)
        let prefs = FeishuBridgePreferences(
            enabled: true,
            appID: "cli_img_test",
            appSecret: "sec_img_test",
            targetID: "ou_owner_1",
            receiveIDType: .openID,
            domain: .feishu
        )

        let result = try await client.downloadMessageImage(
            messageID: "om_retry_1",
            imageKey: "img_v3_retry_1",
            preferences: prefs
        )
        XCTAssertEqual(tokenRequests, 2)
        XCTAssertEqual(resourceRequests, 2)
        XCTAssertEqual(result.url.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: result.url), jpegBytes)
    }

    // MARK: - End-to-End Router Delivery Tests

    @MainActor
    private func makeBoundTestHarness() async throws -> (
        model: WorkspaceModel,
        pane: TerminalPane,
        coordinator: FeishuBridgeCoordinator,
        messaging: MockFeishuMessaging,
        rootID: String
    ) {
        let messaging = MockFeishuMessaging()
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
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
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_img",
            appSecret: "sec_img",
            targetID: "oc_chat_1",
            receiveIDType: .chatID,
            domain: .feishu,
            ownerOpenID: "ou_owner_1"
        ))
        _ = try await coordinator.syncPaneInternal(pane: pane, in: model, force: true, allowCreateTopic: true)
        let rootID = try XCTUnwrap(coordinator.topicStore.binding(for: pane.id)?.rootMessageID)
        return (model, pane, coordinator, messaging, rootID)
    }

    private func makeLocalStubImage(name: String, ext: String = "png") throws -> FeishuDownloadedImage {
        let url = tempDir.appendingPathComponent("\(name).\(ext)")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        try bytes.write(to: url)
        return FeishuDownloadedImage(url: url, contentType: "image/\(ext)", byteCount: bytes.count)
    }

    @MainActor
    func testBoundTopicStandaloneImageDeliversImmediatelyOptionA() async throws {
        let (model, pane, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        let stubImage = try makeLocalStubImage(name: "solo")
        messaging.imageDownloadHandler = { _, _ in stubImage }

        var delivered: [(UUID, String, Bool)] = []
        coordinator.textDeliveryObserver = { id, text, submit in
            delivered.append((id, text, submit))
        }

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_solo_img",
            messageID: "om_solo_img",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "",
            msgType: "image",
            imageKeys: ["img_v3_solo"]
        )))

        XCTAssertEqual(messaging.downloadedImageRequests.count, 1)
        XCTAssertEqual(messaging.downloadedImageRequests.first?.messageID, "om_solo_img")
        XCTAssertEqual(messaging.downloadedImageRequests.first?.imageKey, "img_v3_solo")
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered[0].0, pane.id)
        XCTAssertEqual(delivered[0].1, "\(L("Please inspect this image:")) \(stubImage.url.path)")
        XCTAssertTrue(delivered[0].2)
    }

    @MainActor
    func testBoundTopicPostWithTextAndMultipleImagesDeliversCombinedPrompt() async throws {
        let (model, _, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        let img1 = try makeLocalStubImage(name: "post1")
        let img2 = try makeLocalStubImage(name: "post2")
        messaging.imageDownloadHandler = { _, key in
            key == "img_k1" ? img1 : img2
        }

        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_post_imgs",
            messageID: "om_post_imgs",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "对比这两张截图的差异",
            msgType: "post",
            imageKeys: ["img_k1", "img_k2"]
        )))

        XCTAssertEqual(messaging.downloadedImageRequests.count, 2)
        XCTAssertEqual(deliveredPrompts, ["对比这两张截图的差异 \(img1.url.path) \(img2.url.path)"])
    }

    @MainActor
    func testBoundTopicQuotingImageReusesCacheAndFallsBackToSnapshot() async throws {
        let (model, _, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        let cachedImg = try makeLocalStubImage(name: "cached")
        let oldImg = try makeLocalStubImage(name: "old_snapshot")
        messaging.imageDownloadHandler = { _, key in
            key == "img_cached" ? cachedImg : oldImg
        }
        messaging.snapshotsByMessageID["om_old_img"] = FeishuQuotedMessageSnapshot(
            messageID: "om_old_img",
            msgType: "image",
            imageReferences: [FeishuImageReference(messageID: "om_old_img", imageKey: "img_old")]
        )

        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        // 1. Send image message (cached under om_cached_img)
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_img_1",
            messageID: "om_cached_img",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "",
            msgType: "image",
            imageKeys: ["img_cached"]
        )))
        XCTAssertEqual(messaging.downloadedImageRequests.count, 1)

        // 2. Reply quoting om_cached_img -> cache hit, no re-download and no fetchMessageSnapshot
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_quote_cached",
            messageID: "om_reply_cached",
            rootID: rootID,
            parentID: "om_cached_img",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "把左上角按钮改成蓝色",
            msgType: "text"
        )))
        XCTAssertEqual(messaging.downloadedImageRequests.count, 1, "Quoting a recently downloaded image should reuse cache")
        XCTAssertTrue(messaging.fetchedSnapshotIDs.isEmpty)
        XCTAssertEqual(deliveredPrompts.last, "把左上角按钮改成蓝色 \(cachedImg.url.path)")

        // 3. Reply quoting uncached older image -> falls back to fetchMessageSnapshot + download
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_quote_old",
            messageID: "om_reply_old",
            rootID: rootID,
            parentID: "om_old_img",
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "参考这张旧设计稿",
            msgType: "text"
        )))
        XCTAssertEqual(messaging.fetchedSnapshotIDs, ["om_old_img"])
        XCTAssertEqual(messaging.downloadedImageRequests.count, 2)
        XCTAssertEqual(deliveredPrompts.last, "参考这张旧设计稿 \(oldImg.url.path)")
    }

    @MainActor
    func testBoundTopicImageDownloadFailureRepliesErrorCardWithoutDelivering() async throws {
        let (model, _, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        messaging.imageDownloadHandler = { _, _ in
            throw FeishuImageDownloadError.httpStatus(403)
        }

        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        let beforeReplies = messaging.repliedCards.count
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_fail_img",
            messageID: "om_fail_img",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "",
            msgType: "image",
            imageKeys: ["img_v3_denied"]
        )))

        XCTAssertTrue(deliveredPrompts.isEmpty, "Failed image download must not deliver to terminal pane")
        XCTAssertEqual(messaging.repliedCards.count, beforeReplies + 1)
        let cardText = String(decoding: try XCTUnwrap(messaging.repliedCards.last?.data), as: UTF8.self)
        XCTAssertTrue(cardText.contains("im:resource"), "Error card should explain missing im:resource permission: \(cardText)")
    }

    @MainActor
    func testCollaboratorImageAccessAndUnauthorizedGuestBlocking() async throws {
        let (model, pane, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        let img = try makeLocalStubImage(name: "collab")
        messaging.imageDownloadHandler = { _, _ in img }

        var deliveredPrompts: [String] = []
        coordinator.textDeliveryObserver = { _, text, _ in deliveredPrompts.append(text) }

        // 1. Unauthorized L0 guest cannot trigger downloads or deliveries
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_guest_img",
            messageID: "om_guest_img",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_guest_stranger",
            text: "",
            msgType: "image",
            imageKeys: ["img_guest"]
        )))
        XCTAssertTrue(messaging.downloadedImageRequests.isEmpty)
        XCTAssertTrue(deliveredPrompts.isEmpty)

        // 2. Grant L1 collaborator 1-message quota
        var prefs = coordinator.preferences
        prefs.collaboratorGrants = [
            FeishuCollaboratorGrant(
                granteeOpenID: "ou_collab_1",
                granteeName: "Alice",
                scope: .topic,
                chatID: "oc_chat_1",
                rootMessageID: rootID,
                paneID: pane.id,
                remainingMessages: 1
            )
        ]
        coordinator.setPreferences(prefs)

        // 2a. Download failure must NOT consume collaborator quota
        messaging.imageDownloadHandler = { _, _ in throw FeishuImageDownloadError.httpStatus(500) }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_collab_fail",
            messageID: "om_collab_fail",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_collab_1",
            text: "",
            msgType: "image",
            imageKeys: ["img_collab_fail"]
        )))
        XCTAssertEqual(coordinator.preferences.collaboratorGrants.first?.remainingMessages, 1)
        XCTAssertTrue(deliveredPrompts.isEmpty)

        // 2b. Successful download delivers image and consumes the 1 remaining message quota
        messaging.imageDownloadHandler = { _, _ in img }
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_collab_ok",
            messageID: "om_collab_ok",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_collab_1",
            text: "",
            msgType: "image",
            imageKeys: ["img_collab_ok"]
        )))
        XCTAssertEqual(deliveredPrompts, ["\(L("Please inspect this image:")) \(img.url.path)"])
        XCTAssertTrue(coordinator.preferences.collaboratorGrants.isEmpty, "1-message grant should be exhausted after delivery")
    }

    @MainActor
    func testUnboundP2PImageAndQuotedImagePopulateLauncherDraft() async throws {
        let messaging = MockFeishuMessaging()
        let imgDirect = try makeLocalStubImage(name: "p2p_direct")
        let imgQuoted = try makeLocalStubImage(name: "p2p_quoted")
        messaging.imageDownloadHandler = { _, key in
            key == "img_direct" ? imgDirect : imgQuoted
        }
        messaging.snapshotsByMessageID["om_unbound_img"] = FeishuQuotedMessageSnapshot(
            messageID: "om_unbound_img",
            msgType: "image",
            imageReferences: [FeishuImageReference(messageID: "om_unbound_img", imageKey: "img_quoted")]
        )

        let coordinator = FeishuBridgeCoordinator(
            defaults: defaults,
            messaging: messaging,
            modelsProvider: { [] }
        )
        coordinator.setPreferences(FeishuBridgePreferences(
            enabled: true,
            appID: "cli_p2p",
            appSecret: "sec_p2p",
            targetID: "ou_owner_p2p",
            receiveIDType: .openID,
            domain: .feishu,
            ownerOpenID: "ou_owner_p2p"
        ))

        // 1. Standalone P2P image triggers launcher draft with image path in initialPrompt
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_p2p_img",
            messageID: "om_p2p_img",
            rootID: nil,
            parentID: nil,
            chatID: "oc_dm_1",
            chatType: "p2p",
            senderOpenID: "ou_owner_p2p",
            text: "",
            msgType: "image",
            imageKeys: ["img_direct"]
        )))
        XCTAssertEqual(messaging.postedCards.count, 1)
        let firstDraft = try XCTUnwrap(coordinator.slashHandlers.activeLaunchers.values.first)
        XCTAssertTrue(firstDraft.initialPrompt.contains(imgDirect.url.path))

        // 2. Quoting an unbound image in P2P attaches downloaded image path to launcher draft's quotedContext
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_p2p_quote_img",
            messageID: "om_p2p_quote_reply",
            rootID: "om_unbound_img",
            parentID: "om_unbound_img",
            chatID: "oc_dm_1",
            chatType: "p2p",
            senderOpenID: "ou_owner_p2p",
            text: "分析一下这张架构图",
            msgType: "text"
        )))
        XCTAssertEqual(messaging.postedCards.count, 2)
        let secondCardID = try XCTUnwrap(messaging.postedCards.last?.id)
        let secondDraft = try XCTUnwrap(coordinator.slashHandlers.activeLaunchers[secondCardID])
        XCTAssertEqual(secondDraft.initialPrompt, "分析一下这张架构图")
        XCTAssertEqual(secondDraft.quotedContext, imgQuoted.url.path)
    }

    @MainActor
    func testDeliverTextWrapsSingleLinePromptsInBracketedPasteWhenTerminalSupportsMode2004() async throws {
        let (model, pane, coordinator, messaging, rootID) = try await makeBoundTestHarness()
        defer { model.closeAll() }

        let stubImage = try makeLocalStubImage(name: "cutout", ext: "jpg")
        messaging.imageDownloadHandler = { _, _ in stubImage }

        // Enable DEC mode 2004 (bracketed paste) just as Codex, Claude Code, Agy, and zsh do.
        let enable2004 = Array("\u{1b}[?2004h".utf8)
        tc_terminal_write(pane.engine, enable2004, enable2004.count)

        var sentPayloads: [(data: Data, origin: TerminalInputOrigin)] = []
        let observerToken = pane.addInputObserver { data, origin in
            sentPayloads.append((data, origin))
        }
        defer { pane.removeInputObserver(observerToken) }

        // 1. End-to-end inbound Feishu post message (Chinese text + image path -> single-line composed prompt).
        // Without bracketed paste, Codex treats this raw burst as a PasteBurst and turns the +0.12s Enter into a newline.
        _ = await coordinator.handleInboundEvent(.message(FeishuInboundMessage(
            eventID: "evt_single_line_img_bp",
            messageID: "om_single_line_img_bp",
            rootID: rootID,
            parentID: rootID,
            chatID: "oc_chat_1",
            chatType: "group",
            senderOpenID: "ou_owner_1",
            text: "把这个图片里的主体人物给抠出来：",
            msgType: "post",
            imageKeys: ["img_v3_cutout"]
        )))

        let expectedPrompt = "把这个图片里的主体人物给抠出来： \(stubImage.url.path)"
        let expectedBracketed = Data("\u{1b}[200~\(expectedPrompt)\u{1b}[201~".utf8)
        let firstSent = try XCTUnwrap(sentPayloads.first)
        XCTAssertEqual(firstSent.origin, .feishuBridge)
        XCTAssertEqual(
            firstSent.data,
            expectedBracketed,
            "Single-line inbound prompts must use bracketed paste when DEC mode 2004 is enabled so Codex PasteBurst does not swallow Enter"
        )

        // Drain the deferred Enter from step 1 and verify Enter is sent after the paste.
        try await Task.sleep(nanoseconds: UInt64((FeishuBridgeTopicSharing.submitEnterDelay + 0.06) * 1_000_000_000))
        XCTAssertGreaterThanOrEqual(sentPayloads.count, 2, "Deferred Enter must be sent after bracketed paste")
        XCTAssertEqual(sentPayloads[1].data, Data("\r".utf8))

        // 2. Short multi-character prompts and slash commands also trigger Codex PasteBurst if sent raw.
        for prompt in ["继续", "yes", "/clear", "/new"] {
            sentPayloads.removeAll()
            coordinator.topicSharing.deliverText(to: pane, text: prompt, submit: false)
            XCTAssertEqual(
                sentPayloads.first?.data,
                Data("\u{1b}[200~\(prompt)\u{1b}[201~".utf8),
                "Multi-character prompt '\(prompt)' must use bracketed paste when DEC mode 2004 is enabled"
            )
        }

        // 3. Single printable confirmation keys stay raw so single-key menus matching KeyCode::Char still react.
        for singleKey in ["y", "1", "好"] {
            sentPayloads.removeAll()
            coordinator.topicSharing.deliverText(to: pane, text: singleKey, submit: false)
            XCTAssertEqual(
                sentPayloads.first?.data,
                Data(singleKey.utf8),
                "Single printable key '\(singleKey)' must stay raw instead of bracketed paste"
            )
        }

        // 4. When DEC mode 2004 is OFF, multi-character prompts stay unbracketed (no stray ESC[200~ leaks).
        let disable2004 = Array("\u{1b}[?2004l".utf8)
        tc_terminal_write(pane.engine, disable2004, disable2004.count)
        sentPayloads.removeAll()
        coordinator.topicSharing.deliverText(to: pane, text: expectedPrompt, submit: false)
        XCTAssertEqual(
            sentPayloads.first?.data,
            Data(expectedPrompt.utf8),
            "Non-2004 terminals must receive unbracketed UTF-8 bytes"
        )
    }
}
