import Foundation
import CoreFoundation
import FugueCodingAgents
import FugueFoundation
import os

enum FeishuBridgeError: LocalizedError, Equatable {
    case notConfigured
    case invalidEndpoint(String)
    case httpFailure(Int, String)
    case apiError(Int, String)
    case malformedFrame(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return L("Feishu App ID, App Secret, and Target ID are required.")
        case .invalidEndpoint(let detail):
            return L(format: "Invalid Feishu endpoint: %@", detail)
        case .httpFailure(let status, let detail):
            return "HTTP \(status): \(detail)"
        case .apiError(let code, let message):
            return L(format: "Feishu API (%@): %@", String(code), message)
        case .malformedFrame(let reason):
            return L(format: "Malformed Feishu frame: %@", reason)
        }
    }
}

enum FeishuURLSessions {
    /// Builds a cacheless, cookie-free ephemeral configuration so Feishu HTTP/WebSocket
    /// clients do not allocate Apple's implicit 4 MB in-memory URLCache or duplicate pools.
    static func makeEphemeralConfiguration(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval? = nil,
        waitsForConnectivity: Bool = false,
        maxConnectionsPerHost: Int = 4
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.timeoutIntervalForRequest = requestTimeout
        if let resourceTimeout {
            config.timeoutIntervalForResource = resourceTimeout
        }
        config.waitsForConnectivity = waitsForConnectivity
        return config
    }

    static let sharedHTTP: URLSession = URLSession(
        configuration: makeEphemeralConfiguration(
            requestTimeout: 12,
            resourceTimeout: 20,
            maxConnectionsPerHost: 4
        )
    )

    static let sharedMediaHTTP: URLSession = URLSession(
        configuration: makeEphemeralConfiguration(
            requestTimeout: 15,
            resourceTimeout: 60,
            maxConnectionsPerHost: 2
        )
    )
}

actor FeishuAuthClient {
    static let shared = FeishuAuthClient()

    private struct CacheKey: Hashable, Sendable {
        let apiBase: String
        let appID: String
        let appSecret: String
    }

    private let tokenCache = LockedTTLCache<CacheKey, String>(capacity: 8, defaultTTL: 6900)
    private let session: URLSession
    nonisolated var urlSessionForTesting: URLSession { session }

    init(session: URLSession? = nil) {
        self.session = session ?? FeishuURLSessions.sharedHTTP
    }

    func invalidate() {
        tokenCache.invalidateAll()
    }

    func token(appID: String, appSecret: String, apiBase: String) async throws -> String {
        let cleanBase = FeishuEndpoint.normalizedBase(apiBase)
        let cacheKey = CacheKey(apiBase: cleanBase, appID: appID, appSecret: appSecret)
        if let cachedToken = tokenCache.value(for: cacheKey) {
            return cachedToken
        }
        return try await fetchToken(appID: appID, appSecret: appSecret, cleanBase: cleanBase, cacheKey: cacheKey)
    }

    private func fetchToken(appID: String, appSecret: String, cleanBase: String, cacheKey: CacheKey) async throws -> String {
        let url = try FeishuEndpoint.tenantAccessToken(apiBase: cleanBase)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "app_id": appID,
            "app_secret": appSecret
        ])

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw FeishuBridgeError.httpFailure(status, String(decoding: data.prefix(200), as: UTF8.self))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FeishuBridgeError.apiError(-1, "Invalid JSON from auth endpoint")
        }
        let code = (json["code"] as? Int) ?? -1
        guard code == 0, let token = json["tenant_access_token"] as? String, !token.isEmpty else {
            let msg = (json["msg"] as? String) ?? "Authentication failed"
            throw FeishuBridgeError.apiError(code, msg)
        }
        let expireSeconds = (json["expire"] as? Int) ?? 7200
        let lifetime = TimeInterval(max(60, expireSeconds - 300))
        tokenCache.set(token, for: cacheKey, ttl: lifetime)
        return token
    }
}

struct FeishuBotIdentity: Equatable, Sendable {
    var botName: String? = nil
    var avatarURL: String? = nil
    var chatName: String? = nil
    var chatMode: String? = nil
    var botOpenID: String? = nil
}

/// What Feishu reports about a chat the bot can see (`GET /im/v1/chats/:chat_id`).
struct FeishuChatInfo: Equatable, Sendable {
    var chatID: String
    var name: String
    /// `group` (a regular group), `topic` (a topic-only group) or `p2p`; nil when not reported.
    var chatMode: String? = nil
}

struct FeishuQuotedMessageSnapshot: Equatable, Sendable {
    var messageID: String
    var msgType: String
    var embeddedPaneID: UUID? = nil
    var extractedText: String = ""
    var imageReferences: [FeishuImageReference] = []
    var fileAttachments: [FeishuFileReference] = []
}

protocol FeishuBridgeMessaging: Sendable {
    func validateCredentials(preferences: FeishuBridgePreferences) async throws
    func postCard(cardData: Data, preferences: FeishuBridgePreferences, receiveIDOverride: String?, receiveIDTypeOverride: String?) async throws -> String
    func replyCardInThread(rootMessageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws -> String
    /// Replies to `messageID` with a card: inside its thread when `inThread` is true, otherwise as a
    /// quoted reply in the main chat.
    func replyCard(messageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String
    func patchCard(messageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws
    func deleteMessage(messageID: String, preferences: FeishuBridgePreferences) async -> Bool
    @discardableResult
    func replyText(rootMessageID: String, text: String, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String
    func sendTextMessage(text: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String
    func uploadImage(fileURL: URL, preferences: FeishuBridgePreferences) async throws -> String
    func uploadFile(fileURL: URL, fileType: String?, preferences: FeishuBridgePreferences) async throws -> String
    func sendImageMessage(imageKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String
    func sendFileMessage(fileKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String
    func listChats(preferences: FeishuBridgePreferences, limit: Int) async throws -> [FeishuDiscoveredChat]
    /// Creates a group chat with `ownerOpenID` as its owner and only member besides the bot.
    func createGroupChat(name: String, ownerOpenID: String, preferences: FeishuBridgePreferences) async throws -> FeishuDiscoveredChat
    /// The bots in a group, this bot included, each identified by the open ID its mentions carry.
    func listChatBots(chatID: String, preferences: FeishuBridgePreferences) async throws -> [FeishuChatBot]
    func fetchChatName(chatID: String, preferences: FeishuBridgePreferences) async throws -> String
    /// The chat's name and mode. Fails when the chat does not exist or the bot is not in it.
    func fetchChatInfo(chatID: String, preferences: FeishuBridgePreferences) async throws -> FeishuChatInfo
    func updateChatName(chatID: String, name: String, preferences: FeishuBridgePreferences) async throws
    func fetchIdentity(preferences: FeishuBridgePreferences) async -> FeishuBotIdentity
    func downloadAvatarData(from urlString: String) async -> Data?
    func downloadMessageImage(messageID: String, imageKey: String, preferences: FeishuBridgePreferences) async throws -> FeishuDownloadedImage
    func downloadMessageFile(messageID: String, fileKey: String, fileName: String?, kind: FeishuInboundAttachmentKind, durationMs: Int?, preferences: FeishuBridgePreferences) async throws -> FeishuDownloadedAttachment
    func fetchMessageSnapshot(messageID: String, preferences: FeishuBridgePreferences) async -> FeishuQuotedMessageSnapshot?
    func probeGroupAllMessageScope(chatID: String, preferences: FeishuBridgePreferences) async -> Bool?
    func fetchAppScopes(preferences: FeishuBridgePreferences) async -> FeishuAppScopesFetchResult
    func ensureWebSocketAppConfig(preferences: FeishuBridgePreferences) async -> Bool
    /// Adds an emoji reaction (e.g. `Typing`, `DONE`) to a message; returns the reaction ID, or nil on failure.
    func addReaction(messageID: String, emojiType: String, preferences: FeishuBridgePreferences) async -> String?
    func removeReaction(messageID: String, reactionID: String, preferences: FeishuBridgePreferences) async -> Bool
}

extension FeishuBridgeMessaging {
    /// Test doubles that predate flat layouts only record thread replies; `FeishuIMClient`
    /// implements the real choice.
    func replyCard(messageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
        try await replyCardInThread(rootMessageID: messageID, cardData: cardData, preferences: preferences)
    }
    func sendTextMessage(text: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
        if let replyToMessageID, !replyToMessageID.isEmpty {
            return try await replyText(rootMessageID: replyToMessageID, text: text, inThread: inThread, preferences: preferences)
        }
        throw FeishuBridgeError.notConfigured
    }
    func uploadImage(fileURL: URL, preferences: FeishuBridgePreferences) async throws -> String {
        throw FeishuBridgeError.notConfigured
    }
    func uploadFile(fileURL: URL, fileType: String?, preferences: FeishuBridgePreferences) async throws -> String {
        throw FeishuBridgeError.notConfigured
    }
    func sendImageMessage(imageKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
        throw FeishuBridgeError.notConfigured
    }
    func sendFileMessage(fileKey: String, receiveID: String, receiveIDType: String, replyToMessageID: String?, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
        throw FeishuBridgeError.notConfigured
    }
    func addReaction(messageID: String, emojiType: String, preferences: FeishuBridgePreferences) async -> String? { nil }
    func removeReaction(messageID: String, reactionID: String, preferences: FeishuBridgePreferences) async -> Bool { false }
    func deleteMessage(messageID: String, preferences: FeishuBridgePreferences) async -> Bool { false }
    func listChats(preferences: FeishuBridgePreferences, limit: Int = 50) async throws -> [FeishuDiscoveredChat] { [] }
    func createGroupChat(name: String, ownerOpenID: String, preferences: FeishuBridgePreferences) async throws -> FeishuDiscoveredChat {
        throw FeishuBridgeError.notConfigured
    }
    func listChatBots(chatID: String, preferences: FeishuBridgePreferences) async throws -> [FeishuChatBot] {
        throw FeishuBridgeError.notConfigured
    }
    func fetchChatName(chatID: String, preferences: FeishuBridgePreferences) async throws -> String {
        throw FeishuBridgeError.notConfigured
    }
    /// Doubles that only know chat names report no mode; `FeishuIMClient` asks Feishu for both.
    func fetchChatInfo(chatID: String, preferences: FeishuBridgePreferences) async throws -> FeishuChatInfo {
        FeishuChatInfo(chatID: chatID, name: try await fetchChatName(chatID: chatID, preferences: preferences))
    }
    func updateChatName(chatID: String, name: String, preferences: FeishuBridgePreferences) async throws {
        throw FeishuBridgeError.notConfigured
    }
    func fetchIdentity(preferences: FeishuBridgePreferences) async -> FeishuBotIdentity { FeishuBotIdentity() }
    func downloadAvatarData(from urlString: String) async -> Data? { nil }
    func downloadMessageImage(messageID: String, imageKey: String, preferences: FeishuBridgePreferences) async throws -> FeishuDownloadedImage {
        throw FeishuImageDownloadError.unsupported
    }
    func downloadMessageFile(messageID: String, fileKey: String, fileName: String?, kind: FeishuInboundAttachmentKind, durationMs: Int?, preferences: FeishuBridgePreferences) async throws -> FeishuDownloadedAttachment {
        throw FeishuAttachmentDownloadError.unsupported
    }
    func fetchMessageSnapshot(messageID: String, preferences: FeishuBridgePreferences) async -> FeishuQuotedMessageSnapshot? { nil }
    func probeGroupAllMessageScope(chatID: String, preferences: FeishuBridgePreferences) async -> Bool? { nil }
    func fetchAppScopes(preferences: FeishuBridgePreferences) async -> FeishuAppScopesFetchResult {
        .unavailable("Unsupported")
    }
    func ensureWebSocketAppConfig(preferences: FeishuBridgePreferences) async -> Bool { false }
}

extension FeishuIMClient: FeishuBridgeMessaging {}

final class FeishuIMClient: Sendable {
    static let shared = FeishuIMClient()
    static let maxUploadImageBytes = 10 * 1_048_576
    static let maxUploadFileBytes = 30 * 1_048_576

    private let auth: FeishuAuthClient
    private let session: URLSession
    private let imageDownloader: FeishuInboundImageDownloader
    private let attachmentDownloader: FeishuInboundAttachmentDownloader
    var urlSessionForTesting: URLSession { session }

    init(
        auth: FeishuAuthClient = .shared,
        session: URLSession? = nil,
        imageDownloader: FeishuInboundImageDownloader? = nil,
        attachmentDownloader: FeishuInboundAttachmentDownloader? = nil
    ) {
        self.auth = auth
        self.session = session ?? FeishuURLSessions.sharedHTTP
        self.imageDownloader = imageDownloader ?? FeishuInboundImageDownloader(session: session)
        self.attachmentDownloader = attachmentDownloader ?? FeishuInboundAttachmentDownloader(session: session)
    }

    func validateCredentials(preferences: FeishuBridgePreferences) async throws {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        _ = try await auth.token(
            appID: preferences.trimmedAppID,
            appSecret: preferences.trimmedAppSecret,
            apiBase: preferences.domain.rawValue
        )
    }

    func postCard(cardData: Data, preferences: FeishuBridgePreferences, receiveIDOverride: String? = nil, receiveIDTypeOverride: String? = nil) async throws -> String {
        let receiveID = receiveIDOverride ?? preferences.trimmedTargetID
        let receiveType = receiveIDTypeOverride ?? preferences.effectiveReceiveIDType.rawValue
        guard preferences.hasCredentials, !receiveID.isEmpty else {
            throw FeishuBridgeError.notConfigured
        }
        let url = try FeishuEndpoint.sendMessage(domain: preferences.domain, receiveIDType: receiveType)
        let cardString = FeishuStreamingCardBuilder.redactSecretsInJSON(String(decoding: cardData, as: UTF8.self))
        let body = try JSONSerialization.data(withJSONObject: [
            "receive_id": receiveID,
            "msg_type": "interactive",
            "content": cardString,
            "uuid": UUID().uuidString
        ], options: [.withoutEscapingSlashes])
        let json = try await performAuthenticatedRequest(
            url: url,
            method: "POST",
            body: body,
            preferences: preferences
        )
        guard let dataObj = json["data"] as? [String: Any],
              let messageID = dataObj["message_id"] as? String,
              !messageID.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing message_id in response")
        }
        return messageID
    }

    func replyCardInThread(rootMessageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws -> String {
        try await replyCard(messageID: rootMessageID, cardData: cardData, inThread: true, preferences: preferences)
    }

    func replyCard(messageID rootMessageID: String, cardData: Data, inThread: Bool, preferences: FeishuBridgePreferences) async throws -> String {
        guard preferences.hasCredentials, !rootMessageID.isEmpty else {
            throw FeishuBridgeError.notConfigured
        }
        let url = try FeishuEndpoint.replyMessage(domain: preferences.domain, messageID: rootMessageID)
        let cardString = FeishuStreamingCardBuilder.redactSecretsInJSON(String(decoding: cardData, as: UTF8.self))
        let body = try JSONSerialization.data(withJSONObject: [
            "msg_type": "interactive",
            "content": cardString,
            "reply_in_thread": inThread,
            "uuid": UUID().uuidString
        ], options: [.withoutEscapingSlashes])
        let json = try await performAuthenticatedRequest(
            url: url,
            method: "POST",
            body: body,
            preferences: preferences
        )
        guard let dataObj = json["data"] as? [String: Any],
              let messageID = dataObj["message_id"] as? String,
              !messageID.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing message_id in reply response")
        }
        return messageID
    }

    func patchCard(messageID: String, cardData: Data, preferences: FeishuBridgePreferences) async throws {
        guard preferences.hasCredentials, !messageID.isEmpty else {
            throw FeishuBridgeError.notConfigured
        }
        let url = try FeishuEndpoint.message(domain: preferences.domain, messageID: messageID)
        let cardString = FeishuStreamingCardBuilder.redactSecretsInJSON(String(decoding: cardData, as: UTF8.self))
        let body = try JSONSerialization.data(withJSONObject: [
            "content": cardString
        ], options: [.withoutEscapingSlashes])
        _ = try await performAuthenticatedRequest(
            url: url,
            method: "PATCH",
            body: body,
            preferences: preferences
        )
    }

    func deleteMessage(messageID: String, preferences: FeishuBridgePreferences) async -> Bool {
        let trimmedID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, !trimmedID.isEmpty,
              let url = try? FeishuEndpoint.message(domain: preferences.domain, messageID: trimmedID) else {
            return false
        }
        do {
            _ = try await performAuthenticatedRequest(
                url: url,
                method: "DELETE",
                body: nil,
                preferences: preferences
            )
            return true
        } catch {
            FeishuBridgeLogger.transport.debug("deleteMessage failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// `POST /open-apis/im/v1/messages/:message_id/reactions`. Non-fatal: a bot without the reaction
    /// scope simply gets no progress reaction.
    func addReaction(messageID: String, emojiType: String, preferences: FeishuBridgePreferences) async -> String? {
        let trimmedID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, !trimmedID.isEmpty, !emojiType.isEmpty,
              let url = try? FeishuEndpoint.reactions(domain: preferences.domain, messageID: trimmedID),
              let body = try? JSONSerialization.data(withJSONObject: ["reaction_type": ["emoji_type": emojiType]]) else {
            return nil
        }
        do {
            let json = try await performAuthenticatedRequest(url: url, method: "POST", body: body, preferences: preferences)
            let reactionID = (json["data"] as? [String: Any])?["reaction_id"] as? String
            return (reactionID?.isEmpty == false) ? reactionID : nil
        } catch {
            return nil
        }
    }

    /// `DELETE /open-apis/im/v1/messages/:message_id/reactions/:reaction_id`.
    func removeReaction(messageID: String, reactionID: String, preferences: FeishuBridgePreferences) async -> Bool {
        let trimmedID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, !trimmedID.isEmpty, !reactionID.isEmpty,
              let url = try? FeishuEndpoint.reaction(domain: preferences.domain, messageID: trimmedID, reactionID: reactionID) else {
            return false
        }
        do {
            _ = try await performAuthenticatedRequest(url: url, method: "DELETE", body: nil, preferences: preferences)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func replyText(rootMessageID: String, text: String, inThread: Bool = true, preferences: FeishuBridgePreferences) async throws -> String {
        try await sendTextMessage(
            text: text,
            receiveID: "",
            receiveIDType: "",
            replyToMessageID: rootMessageID,
            inThread: inThread,
            preferences: preferences
        )
    }

    @discardableResult
    func sendTextMessage(
        text: String,
        receiveID: String,
        receiveIDType: String,
        replyToMessageID: String?,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        let redactedText = FeishuStreamingCardBuilder.redactSensitiveAuditPatterns(text)
        let contentData = try JSONSerialization.data(withJSONObject: ["text": redactedText])
        let contentString = String(decoding: contentData, as: UTF8.self)
        return try await sendOrReplyMessage(
            msgType: "text",
            contentString: contentString,
            receiveID: receiveID,
            receiveIDType: receiveIDType,
            replyToMessageID: replyToMessageID,
            inThread: inThread,
            preferences: preferences
        )
    }

    func uploadImage(fileURL: URL, preferences: FeishuBridgePreferences) async throws -> String {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let fileData = try readBoundedUploadData(at: fileURL, maxBytes: Self.maxUploadImageBytes, kindLabel: "image")
        let url = try FeishuEndpoint.uploadImage(domain: preferences.domain)
        let json = try await performAuthenticatedMultipartUpload(
            url: url,
            fields: [("image_type", "message")],
            fileFieldName: "image",
            fileName: fileURL.lastPathComponent,
            mimeType: Self.mimeType(for: fileURL),
            fileData: fileData,
            preferences: preferences
        )
        guard let imageKey = (json["data"] as? [String: Any])?["image_key"] as? String, !imageKey.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing image_key in upload response")
        }
        return imageKey
    }

    func uploadFile(fileURL: URL, fileType: String? = nil, preferences: FeishuBridgePreferences) async throws -> String {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let fileData = try readBoundedUploadData(at: fileURL, maxBytes: Self.maxUploadFileBytes, kindLabel: "file")
        let resolvedFileType = fileType?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? fileType!.trimmingCharacters(in: .whitespacesAndNewlines)
            : FeishuInboundAttachmentDownloader.inferFeishuUploadFileType(for: fileURL)
        let url = try FeishuEndpoint.uploadFile(domain: preferences.domain)
        let json = try await performAuthenticatedMultipartUpload(
            url: url,
            fields: [
                ("file_type", resolvedFileType),
                ("file_name", fileURL.lastPathComponent)
            ],
            fileFieldName: "file",
            fileName: fileURL.lastPathComponent,
            mimeType: Self.mimeType(for: fileURL),
            fileData: fileData,
            preferences: preferences
        )
        guard let fileKey = (json["data"] as? [String: Any])?["file_key"] as? String, !fileKey.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing file_key in upload response")
        }
        return fileKey
    }

    @discardableResult
    func sendImageMessage(
        imageKey: String,
        receiveID: String,
        receiveIDType: String,
        replyToMessageID: String?,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        let contentData = try JSONSerialization.data(withJSONObject: ["image_key": imageKey])
        return try await sendOrReplyMessage(
            msgType: "image",
            contentString: String(decoding: contentData, as: UTF8.self),
            receiveID: receiveID,
            receiveIDType: receiveIDType,
            replyToMessageID: replyToMessageID,
            inThread: inThread,
            preferences: preferences
        )
    }

    @discardableResult
    func sendFileMessage(
        fileKey: String,
        receiveID: String,
        receiveIDType: String,
        replyToMessageID: String?,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        let contentData = try JSONSerialization.data(withJSONObject: ["file_key": fileKey])
        return try await sendOrReplyMessage(
            msgType: "file",
            contentString: String(decoding: contentData, as: UTF8.self),
            receiveID: receiveID,
            receiveIDType: receiveIDType,
            replyToMessageID: replyToMessageID,
            inThread: inThread,
            preferences: preferences
        )
    }

    private func sendOrReplyMessage(
        msgType: String,
        contentString: String,
        receiveID: String,
        receiveIDType: String,
        replyToMessageID: String?,
        inThread: Bool,
        preferences: FeishuBridgePreferences
    ) async throws -> String {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let url: URL
        let payload: [String: Any]
        let cleanReplyTo = replyToMessageID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanReplyTo.isEmpty {
            url = try FeishuEndpoint.replyMessage(domain: preferences.domain, messageID: cleanReplyTo)
            payload = [
                "msg_type": msgType,
                "content": contentString,
                "reply_in_thread": inThread,
                "uuid": UUID().uuidString
            ]
        } else {
            let cleanReceiveID = receiveID.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanReceiveType = receiveIDType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanReceiveID.isEmpty, !cleanReceiveType.isEmpty else {
                throw FeishuBridgeError.notConfigured
            }
            url = try FeishuEndpoint.sendMessage(domain: preferences.domain, receiveIDType: cleanReceiveType)
            payload = [
                "receive_id": cleanReceiveID,
                "msg_type": msgType,
                "content": contentString,
                "uuid": UUID().uuidString
            ]
        }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let json = try await performAuthenticatedRequest(
            url: url,
            method: "POST",
            body: body,
            preferences: preferences
        )
        return (json["data"] as? [String: Any])?["message_id"] as? String ?? ""
    }

    private func readBoundedUploadData(at fileURL: URL, maxBytes: Int, kindLabel: String) throws -> Data {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0 else {
            throw FeishuBridgeError.apiError(-1, "Cannot upload an empty \(kindLabel): \(fileURL.lastPathComponent)")
        }
        guard fileSize <= maxBytes else {
            let maxMB = max(1, maxBytes / 1_048_576)
            throw FeishuBridgeError.apiError(-1, "\(kindLabel.capitalized) exceeds the \(maxMB) MB Feishu upload limit: \(fileURL.lastPathComponent)")
        }
        return try Data(contentsOf: fileURL)
    }

    private func performAuthenticatedMultipartUpload(
        url: URL,
        fields: [(String, String)],
        fileFieldName: String,
        fileName: String,
        mimeType: String,
        fileData: Data,
        preferences: FeishuBridgePreferences,
        retried: Bool = false
    ) async throws -> [String: Any] {
        let token = try await auth.token(
            appID: preferences.trimmedAppID,
            appSecret: preferences.trimmedAppSecret,
            apiBase: preferences.domain.rawValue
        )
        let boundary = "FugueFeishuBoundary-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        let safeFileName = fileName.replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(safeFileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let code = (json["code"] as? Int) ?? (status == 200 ? 0 : -1)

        if !retried && (status == 401 || code == 99991663 || code == 99991668) {
            await auth.invalidate()
            return try await performAuthenticatedMultipartUpload(
                url: url,
                fields: fields,
                fileFieldName: fileFieldName,
                fileName: fileName,
                mimeType: mimeType,
                fileData: fileData,
                preferences: preferences,
                retried: true
            )
        }

        guard (200..<300).contains(status), code == 0 else {
            let msg = (json["msg"] as? String) ?? String(decoding: data.prefix(200), as: UTF8.self)
            throw FeishuBridgeError.apiError(code, msg)
        }
        return json
    }

    private static func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        case "json": return "application/json"
        case "txt", "log": return "text/plain"
        case "md": return "text/markdown"
        case "csv": return "text/csv"
        case "mp4": return "video/mp4"
        case "opus", "ogg": return "audio/ogg"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    func listChats(preferences: FeishuBridgePreferences, limit: Int = 50) async throws -> [FeishuDiscoveredChat] {
        guard preferences.hasCredentials else {
            throw FeishuBridgeError.notConfigured
        }
        let url = try FeishuEndpoint.chats(domain: preferences.domain, limit: limit)
        let json = try await performAuthenticatedRequest(
            url: url,
            method: "GET",
            body: nil,
            preferences: preferences
        )
        let dataObj = json["data"] as? [String: Any]
        let items = dataObj?["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item["chat_id"] as? String, !id.isEmpty else { return nil }
            let name = (item["name"] as? String) ?? ""
            let rawMode = (item["chat_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chatMode = (rawMode?.isEmpty == false) ? rawMode : nil
            return FeishuDiscoveredChat(id: id, name: name, chatMode: chatMode)
        }
    }

    func createGroupChat(name: String, ownerOpenID: String, preferences: FeishuBridgePreferences) async throws -> FeishuDiscoveredChat {
        let owner = ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, !owner.isEmpty else {
            throw FeishuBridgeError.notConfigured
        }
        let url = try FeishuEndpoint.createChat(domain: preferences.domain)
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "owner_id": owner,
            "user_id_list": [owner],
            "chat_mode": "group",
            "chat_type": "private"
        ])
        let json = try await performAuthenticatedRequest(url: url, method: "POST", body: body, preferences: preferences)
        guard let chatID = (json["data"] as? [String: Any])?["chat_id"] as? String, !chatID.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing chat_id in create chat response")
        }
        return FeishuDiscoveredChat(id: chatID, name: name)
    }

    func listChatBots(chatID: String, preferences: FeishuBridgePreferences) async throws -> [FeishuChatBot] {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        // Undocumented but long-standing: `bot_id` is the open ID this app sees in the bot's mentions.
        let url = try FeishuEndpoint.chatBots(domain: preferences.domain, chatID: chatID)
        let json = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
        guard let items = (json["data"] as? [String: Any])?["items"] as? [[String: Any]] else {
            throw FeishuBridgeError.apiError(-1, "Missing items in chat bots response")
        }
        return items.compactMap { item in
            let openID = ((item["bot_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = ((item["bot_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !openID.isEmpty || !name.isEmpty else { return nil }
            return FeishuChatBot(openID: openID, name: name)
        }
    }

    func fetchChatName(chatID: String, preferences: FeishuBridgePreferences) async throws -> String {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let url = try FeishuEndpoint.chat(domain: preferences.domain, chatID: chatID)
        let json = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
        guard let name = (json["data"] as? [String: Any])?["name"] as? String else {
            throw FeishuBridgeError.apiError(-1, "Missing name in chat info response")
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fetchChatInfo(chatID: String, preferences: FeishuBridgePreferences) async throws -> FeishuChatInfo {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let url = try FeishuEndpoint.chat(domain: preferences.domain, chatID: chatID)
        let json = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
        guard let data = json["data"] as? [String: Any], let name = data["name"] as? String else {
            throw FeishuBridgeError.apiError(-1, "Missing name in chat info response")
        }
        let mode = (data["chat_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return FeishuChatInfo(
            chatID: chatID,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            chatMode: (mode?.isEmpty ?? true) ? nil : mode
        )
    }

    func updateChatName(chatID: String, name: String, preferences: FeishuBridgePreferences) async throws {
        guard preferences.hasCredentials else { throw FeishuBridgeError.notConfigured }
        let url = try FeishuEndpoint.chat(domain: preferences.domain, chatID: chatID)
        let body = try JSONSerialization.data(withJSONObject: ["name": name])
        _ = try await performAuthenticatedRequest(url: url, method: "PUT", body: body, preferences: preferences)
    }

    func fetchIdentity(preferences: FeishuBridgePreferences) async -> FeishuBotIdentity {
        guard preferences.hasCredentials else { return FeishuBotIdentity() }
        var out = FeishuBotIdentity()

        do {
            let botURL = try FeishuEndpoint.botInfo(domain: preferences.domain)
            let json = try await performAuthenticatedRequest(url: botURL, method: "GET", body: nil, preferences: preferences)
            if let bot = json["bot"] as? [String: Any] {
                if let name = bot["app_name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.botName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let avatar = bot["avatar_url"] as? String, !avatar.isEmpty {
                    out.avatarURL = avatar
                }
                if let openID = bot["open_id"] as? String, !openID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.botOpenID = openID.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        } catch {
            FeishuBridgeLogger.transport.debug("fetchIdentity botInfo failed: \(error.localizedDescription, privacy: .public)")
        }

        let target = preferences.trimmedTargetID
        if preferences.effectiveReceiveIDType == .chatID, target.hasPrefix("oc_") {
            do {
                let chatURL = try FeishuEndpoint.chat(domain: preferences.domain, chatID: target)
                let json = try await performAuthenticatedRequest(url: chatURL, method: "GET", body: nil, preferences: preferences)
                if let data = json["data"] as? [String: Any] {
                    if let name = data["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.chatName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let mode = data["chat_mode"] as? String, !mode.isEmpty {
                        out.chatMode = mode
                    }
                }
            } catch {
                FeishuBridgeLogger.transport.debug("fetchIdentity chat info failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return out
    }

    func downloadAvatarData(from urlString: String) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            return data
        } catch {
            FeishuBridgeLogger.transport.debug("downloadAvatarData failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func downloadMessageImage(
        messageID: String,
        imageKey: String,
        preferences: FeishuBridgePreferences
    ) async throws -> FeishuDownloadedImage {
        guard preferences.hasCredentials else {
            throw FeishuImageDownloadError.notConfigured
        }
        let cleanMessageID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanImageKey = imageKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMessageID.isEmpty, !cleanImageKey.isEmpty else {
            throw FeishuImageDownloadError.invalidReference
        }
        let url: URL
        do {
            url = try FeishuEndpoint.messageResource(
                domain: preferences.domain,
                messageID: cleanMessageID,
                fileKey: cleanImageKey,
                type: "image"
            )
        } catch {
            throw FeishuImageDownloadError.invalidReference
        }

        let token = try await auth.token(
            appID: preferences.trimmedAppID,
            appSecret: preferences.trimmedAppSecret,
            apiBase: preferences.domain.rawValue
        )
        do {
            return try await imageDownloader.download(url: url, bearerToken: token)
        } catch FeishuImageDownloadError.httpStatus(401) {
            FeishuBridgeLogger.transport.info("Image resource download returned 401; refreshing tenant token")
            await auth.invalidate()
            let freshToken = try await auth.token(
                appID: preferences.trimmedAppID,
                appSecret: preferences.trimmedAppSecret,
                apiBase: preferences.domain.rawValue
            )
            return try await imageDownloader.download(url: url, bearerToken: freshToken)
        }
    }

    func downloadMessageFile(
        messageID: String,
        fileKey: String,
        fileName: String?,
        kind: FeishuInboundAttachmentKind,
        durationMs: Int?,
        preferences: FeishuBridgePreferences
    ) async throws -> FeishuDownloadedAttachment {
        guard preferences.hasCredentials else {
            throw FeishuAttachmentDownloadError.notConfigured
        }
        let cleanMessageID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFileKey = fileKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMessageID.isEmpty, !cleanFileKey.isEmpty else {
            throw FeishuAttachmentDownloadError.invalidReference
        }
        let url: URL
        do {
            url = try FeishuEndpoint.messageResource(
                domain: preferences.domain,
                messageID: cleanMessageID,
                fileKey: cleanFileKey,
                type: "file"
            )
        } catch {
            throw FeishuAttachmentDownloadError.invalidReference
        }

        let token = try await auth.token(
            appID: preferences.trimmedAppID,
            appSecret: preferences.trimmedAppSecret,
            apiBase: preferences.domain.rawValue
        )
        do {
            return try await attachmentDownloader.download(
                url: url,
                bearerToken: token,
                preferredFileName: fileName,
                kind: kind,
                durationMs: durationMs
            )
        } catch FeishuAttachmentDownloadError.httpStatus(401) {
            FeishuBridgeLogger.transport.info("File resource download returned 401; refreshing tenant token")
            await auth.invalidate()
            let freshToken = try await auth.token(
                appID: preferences.trimmedAppID,
                appSecret: preferences.trimmedAppSecret,
                apiBase: preferences.domain.rawValue
            )
            return try await attachmentDownloader.download(
                url: url,
                bearerToken: freshToken,
                preferredFileName: fileName,
                kind: kind,
                durationMs: durationMs
            )
        }
    }

    func fetchMessageSnapshot(messageID: String, preferences: FeishuBridgePreferences) async -> FeishuQuotedMessageSnapshot? {
        let trimmedID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, !trimmedID.isEmpty else { return nil }

        // Try `raw_card_content` first so Card 2.0 interactive payloads return full elements;
        // fall back to plain `GET /im/v1/messages/{id}` (which returns `merge_forward` trees reliably).
        let candidateURLs: [URL] = [
            try? FeishuEndpoint.message(domain: preferences.domain, messageID: trimmedID, queryItems: [
                URLQueryItem(name: "user_id_type", value: "open_id"),
                URLQueryItem(name: "card_msg_content_type", value: "raw_card_content")
            ]),
            try? FeishuEndpoint.message(domain: preferences.domain, messageID: trimmedID, queryItems: [
                URLQueryItem(name: "user_id_type", value: "open_id")
            ])
        ].compactMap { $0 }

        for url in candidateURLs {
            do {
                let json = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
                if let dataObj = json["data"] as? [String: Any],
                   let items = dataObj["items"] as? [[String: Any]],
                   !items.isEmpty,
                   let snapshot = FeishuInboundParser.extractSnapshotFromMessageItems(items, rootMessageID: trimmedID),
                   (!snapshot.extractedText.isEmpty || snapshot.embeddedPaneID != nil || !snapshot.imageReferences.isEmpty || !snapshot.fileAttachments.isEmpty) {
                    return snapshot
                }
            } catch {
                FeishuBridgeLogger.transport.debug("fetchMessageSnapshot attempt failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }

    func probeGroupAllMessageScope(chatID: String, preferences: FeishuBridgePreferences) async -> Bool? {
        let trimmedChat = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferences.hasCredentials, trimmedChat.hasPrefix("oc_"),
              let url = try? FeishuEndpoint.listChatMessages(domain: preferences.domain, chatID: trimmedChat, pageSize: 1) else {
            return nil
        }
        do {
            _ = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
            return true
        } catch let FeishuBridgeError.apiError(code, msg) {
            if code == 230027 || msg.contains("im:message.group_msg") {
                return false
            }
            return nil
        } catch let FeishuBridgeError.httpFailure(_, detail) {
            if detail.contains("230027") || detail.contains("im:message.group_msg") {
                return false
            }
            return nil
        } catch {
            return nil
        }
    }

    func fetchAppScopes(preferences: FeishuBridgePreferences) async -> FeishuAppScopesFetchResult {
        guard preferences.hasCredentials else {
            return .unavailable(FeishuBridgeError.notConfigured.localizedDescription)
        }
        guard let url = try? FeishuEndpoint.appScopes(domain: preferences.domain) else {
            return .unavailable("Invalid scopes endpoint")
        }
        do {
            let json = try await performAuthenticatedRequest(url: url, method: "GET", body: nil, preferences: preferences)
            guard let dataObj = json["data"] as? [String: Any],
                  let rows = dataObj["scopes"] as? [[String: Any]] else {
                return .unavailable("Missing scopes list in response")
            }
            var grantedTenant = Set<String>()
            var grantedUser = Set<String>()
            for row in rows {
                guard let status = row["grant_status"] as? Int, status == 1,
                      let name = (row["scope_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    continue
                }
                let scopeType = (row["scope_type"] as? String)?.lowercased() ?? ""
                if scopeType == "tenant" {
                    grantedTenant.insert(name)
                } else if scopeType == "user" {
                    grantedUser.insert(name)
                }
            }
            return .granted(tenant: grantedTenant, user: grantedUser)
        } catch let FeishuBridgeError.apiError(code, msg) {
            if code == 99991672 || msg.contains(FeishuSetupPlan.selfManageScope) {
                return .missingSelfManageScope
            }
            return .unavailable(msg)
        } catch let FeishuBridgeError.httpFailure(_, detail) {
            if detail.contains("99991672") || detail.contains(FeishuSetupPlan.selfManageScope) {
                return .missingSelfManageScope
            }
            return .unavailable(detail)
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    func ensureWebSocketAppConfig(preferences: FeishuBridgePreferences) async -> Bool {
        let appID = preferences.trimmedAppID
        guard preferences.hasCredentials, !appID.isEmpty,
              let url = try? FeishuEndpoint.appConfig(domain: preferences.domain, appID: appID),
              let body = try? JSONSerialization.data(withJSONObject: [
                  "event": ["subscription_type": "websocket"],
                  "callback": ["callback_type": "websocket"]
              ]) else {
            return false
        }
        do {
            _ = try await performAuthenticatedRequest(url: url, method: "PATCH", body: body, preferences: preferences)
            return true
        } catch {
            FeishuBridgeLogger.transport.debug("ensureWebSocketAppConfig skipped/failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func performAuthenticatedRequest(
        url: URL,
        method: String,
        body: Data?,
        preferences: FeishuBridgePreferences,
        retried: Bool = false
    ) async throws -> [String: Any] {
        let token = try await auth.token(
            appID: preferences.trimmedAppID,
            appSecret: preferences.trimmedAppSecret,
            apiBase: preferences.domain.rawValue
        )
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let code = (json["code"] as? Int) ?? (status == 200 ? 0 : -1)

        if !retried && (status == 401 || code == 99991663 || code == 99991668) {
            FeishuBridgeLogger.transport.info("Auth token expired (status=\(status), code=\(code)); refreshing token")
            await auth.invalidate()
            return try await performAuthenticatedRequest(
                url: url,
                method: method,
                body: body,
                preferences: preferences,
                retried: true
            )
        }

        // Enterprise Feishu DLP content audit (`230028` / `11312` / `11248` / `18054`).
        // Insert invisible zero-width break after `***@` and mask phones/secrets, then retry once with a fresh `uuid`.
        let auditCodes: Set<Int> = [230028, 11312, 11248, 18054]
        if !retried && auditCodes.contains(code),
           let body,
           var payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
           let contentStr = payload["content"] as? String {
            FeishuBridgeLogger.transport.warning("Feishu DLP audit rejected payload (code=\(code)); retrying with aggressive redaction")
            let scrubbed = FeishuStreamingCardBuilder.redactSensitiveAuditPatternsInJSON(contentStr, aggressive: true)
            if scrubbed != contentStr {
                payload["content"] = scrubbed
                if payload["uuid"] != nil {
                    payload["uuid"] = UUID().uuidString
                }
                if let scrubbedBody = try? JSONSerialization.data(withJSONObject: payload) {
                    return try await performAuthenticatedRequest(
                        url: url,
                        method: method,
                        body: scrubbedBody,
                        preferences: preferences,
                        retried: true
                    )
                }
            }
        }

        guard (200..<300).contains(status), code == 0 else {
            let msg = (json["msg"] as? String) ?? String(decoding: data.prefix(200), as: UTF8.self)
            FeishuBridgeLogger.transport.warning("Feishu API failed method=\(method, privacy: .public) status=\(status) code=\(code) msg=\(msg, privacy: .public)")
            throw FeishuBridgeError.apiError(code, msg)
        }
        return json
    }
}

// MARK: - Feishu WebSocket Binary Frame Codec (Protobuf Wire Format)

struct FeishuFrameHeader: Equatable, Sendable {
    var key: String
    var value: String
}

struct FeishuFrame: Equatable, Sendable {
    var sequenceID: UInt64
    var logID: UInt64
    var service: Int32
    var method: Int32
    var headers: [FeishuFrameHeader]
    var payloadEncoding: String?
    var payloadType: String?
    var payload: Data?
    var logIDNew: String?

    func header(_ key: String) -> String? {
        headers.first { $0.key == key }?.value
    }

    mutating func setHeader(_ key: String, _ value: String) {
        if let idx = headers.firstIndex(where: { $0.key == key }) {
            headers[idx].value = value
        } else {
            headers.append(FeishuFrameHeader(key: key, value: value))
        }
    }
}

enum FeishuFrameCodec {
    static func encode(_ frame: FeishuFrame) -> Data {
        var out = Data()
        ProtobufWireEncoder.appendVarintField(1, value: frame.sequenceID, to: &out)
        ProtobufWireEncoder.appendVarintField(2, value: frame.logID, to: &out)
        ProtobufWireEncoder.appendVarintField(3, value: UInt64(bitPattern: Int64(frame.service)), to: &out)
        ProtobufWireEncoder.appendVarintField(4, value: UInt64(bitPattern: Int64(frame.method)), to: &out)

        for header in frame.headers {
            var hData = Data()
            ProtobufWireEncoder.appendStringField(1, value: header.key, to: &hData)
            ProtobufWireEncoder.appendStringField(2, value: header.value, to: &hData)
            ProtobufWireEncoder.appendBytesField(5, value: hData, to: &out)
        }
        if let pe = frame.payloadEncoding, !pe.isEmpty {
            ProtobufWireEncoder.appendStringField(6, value: pe, to: &out)
        }
        if let pt = frame.payloadType, !pt.isEmpty {
            ProtobufWireEncoder.appendStringField(7, value: pt, to: &out)
        }
        if let payload = frame.payload, !payload.isEmpty {
            ProtobufWireEncoder.appendBytesField(8, value: payload, to: &out)
        }
        if let logIDNew = frame.logIDNew, !logIDNew.isEmpty {
            ProtobufWireEncoder.appendStringField(9, value: logIDNew, to: &out)
        }
        return out
    }

    /// Decodes a Feishu protobuf wire frame honoring proto3 default-0 omission (e.g. `method=0`
    /// control/pong frames and `seqID=0` / `logID=0` omitted on the wire).
    static func decode(_ data: Data) throws -> FeishuFrame {
        guard !data.isEmpty else {
            throw FeishuBridgeError.malformedFrame("Empty frame")
        }
        var scanner = ProtobufWireScanner(data)

        var seqID: UInt64 = 0
        var logID: UInt64 = 0
        var service: Int32 = 0
        var method: Int32 = 0
        var headers: [FeishuFrameHeader] = []
        var payloadEncoding: String?
        var payloadType: String?
        var payload: Data?
        var logIDNew: String?

        do {
            while let field = try scanner.nextField() {
                switch (field.number, field.value) {
                case (1, .varint(let v)):
                    seqID = v
                case (2, .varint(let v)):
                    logID = v
                case (3, .varint(let v)):
                    service = Int32(truncatingIfNeeded: Int64(bitPattern: v))
                case (4, .varint(let v)):
                    method = Int32(truncatingIfNeeded: Int64(bitPattern: v))
                case (5, .lengthDelimited(let slice)):
                    headers.append(try decodeHeader(slice))
                case (6, .lengthDelimited(let slice)):
                    payloadEncoding = String(data: slice, encoding: .utf8)
                case (7, .lengthDelimited(let slice)):
                    payloadType = String(data: slice, encoding: .utf8)
                case (8, .lengthDelimited(let slice)):
                    payload = slice
                case (9, .lengthDelimited(let slice)):
                    logIDNew = String(data: slice, encoding: .utf8)
                default:
                    continue
                }
            }
        } catch let wireError as ProtobufWireError {
            throw FeishuBridgeError.malformedFrame(wireError.reason)
        }

        return FeishuFrame(
            sequenceID: seqID,
            logID: logID,
            service: service,
            method: method,
            headers: headers,
            payloadEncoding: payloadEncoding,
            payloadType: payloadType,
            payload: payload,
            logIDNew: logIDNew
        )
    }

    private static func decodeHeader(_ data: Data) throws -> FeishuFrameHeader {
        var scanner = ProtobufWireScanner(data)
        var key: String?
        var value = ""

        do {
            while let field = try scanner.nextField() {
                switch (field.number, field.value) {
                case (1, .lengthDelimited(let slice)):
                    key = String(data: slice, encoding: .utf8)
                case (2, .lengthDelimited(let slice)):
                    value = String(data: slice, encoding: .utf8) ?? ""
                default:
                    continue
                }
            }
        } catch let wireError as ProtobufWireError {
            throw FeishuBridgeError.malformedFrame(wireError.reason)
        }

        guard let k = key, !k.isEmpty else {
            throw FeishuBridgeError.malformedFrame("Header missing key")
        }
        return FeishuFrameHeader(key: k, value: value)
    }
}

final class FeishuFragmentAssembler {
    static let defaultMaxBufferedBytes = 4 * 1024 * 1024
    static let defaultMaxBuckets = 64
    static let defaultMaxPartsPerMessage = 256
    static let defaultBucketTTL: TimeInterval = 15.0

    private struct Bucket {
        var total: Int
        var parts: [Int: Data]
        var byteCount: Int
        var createdAt: Date
    }

    let maxBufferedBytes: Int
    let maxBuckets: Int
    let maxPartsPerMessage: Int
    let bucketTTL: TimeInterval

    private var buckets: [String: Bucket] = [:]
    private(set) var totalBufferedBytes = 0

    var activeBucketCount: Int { buckets.count }

    init(
        maxBufferedBytes: Int = FeishuFragmentAssembler.defaultMaxBufferedBytes,
        maxBuckets: Int = FeishuFragmentAssembler.defaultMaxBuckets,
        maxPartsPerMessage: Int = FeishuFragmentAssembler.defaultMaxPartsPerMessage,
        bucketTTL: TimeInterval = FeishuFragmentAssembler.defaultBucketTTL
    ) {
        self.maxBufferedBytes = max(1, maxBufferedBytes)
        self.maxBuckets = max(1, maxBuckets)
        self.maxPartsPerMessage = max(1, maxPartsPerMessage)
        self.bucketTTL = max(0.1, bucketTTL)
    }

    func ingest(messageID: String?, sum: Int, seq: Int, payload: Data, now: Date = Date()) -> Data? {
        expireStaleBuckets(now: now)
        if sum <= 1 { return payload }
        guard let messageID, !messageID.isEmpty,
              sum <= maxPartsPerMessage,
              seq >= 0, seq < sum,
              payload.count <= maxBufferedBytes else {
            return nil
        }

        var bucket = buckets[messageID] ?? Bucket(total: sum, parts: [:], byteCount: 0, createdAt: now)
        // Reject inconsistent fragment total for an active message ID.
        if bucket.total != sum {
            removeBucket(forKey: messageID)
            return nil
        }
        if let existingPart = bucket.parts[seq] {
            totalBufferedBytes -= existingPart.count
            bucket.byteCount -= existingPart.count
        }
        bucket.parts[seq] = payload
        bucket.byteCount += payload.count
        totalBufferedBytes += payload.count
        buckets[messageID] = bucket

        if bucket.parts.count == sum {
            var combined = Data()
            combined.reserveCapacity(bucket.byteCount)
            for i in 0..<sum {
                guard let part = bucket.parts[i] else {
                    evictIfOverLimits(preserving: messageID)
                    return nil
                }
                combined.append(part)
            }
            removeBucket(forKey: messageID)
            return combined
        }

        evictIfOverLimits(preserving: messageID)
        return nil
    }

    private func expireStaleBuckets(now: Date) {
        let expiredKeys = buckets.compactMap { key, bucket -> String? in
            now.timeIntervalSince(bucket.createdAt) >= bucketTTL ? key : nil
        }
        for key in expiredKeys {
            removeBucket(forKey: key)
        }
    }

    private func evictIfOverLimits(preserving activeKey: String) {
        while buckets.count > maxBuckets || totalBufferedBytes > maxBufferedBytes {
            let candidate = buckets
                .filter { $0.key != activeKey }
                .min { $0.value.createdAt < $1.value.createdAt }?.key
                ?? buckets.min { $0.value.createdAt < $1.value.createdAt }?.key
            guard let evictKey = candidate else { break }
            removeBucket(forKey: evictKey)
        }
    }

    private func removeBucket(forKey key: String) {
        if let removed = buckets.removeValue(forKey: key) {
            totalBufferedBytes = max(0, totalBufferedBytes - removed.byteCount)
        }
    }
}

// MARK: - Inbound Event Parsing

struct FeishuMessageMention: Equatable, Sendable {
    var key: String
    var openID: String
    var name: String
}

struct FeishuInboundMessage: Equatable, Sendable {
    var eventID: String
    var messageID: String
    var rootID: String?
    var parentID: String?
    var chatID: String
    var chatType: String
    var senderOpenID: String
    var text: String
    var mentions: [FeishuMessageMention] = []
    var msgType: String = "text"
    var embeddedPaneID: UUID? = nil
    var imageKeys: [String] = []
    var fileAttachments: [FeishuFileReference] = []

    var imageReferences: [FeishuImageReference] {
        imageKeys.map { FeishuImageReference(messageID: messageID, imageKey: $0) }
    }
}

struct FeishuInboundCardAction: Equatable, Sendable {
    var eventID: String
    var openMessageID: String
    var openChatID: String
    var operatorOpenID: String
    var value: [String: String]
    var formValue: [String: String] = [:]
}

enum FeishuInboundEvent: Equatable, Sendable {
    case message(FeishuInboundMessage)
    case cardAction(FeishuInboundCardAction)

    var eventID: String {
        switch self {
        case .message(let m): return m.eventID
        case .cardAction(let c): return c.eventID
        }
    }
}

enum FeishuInboundParser {
    static func parse(payload: Data) -> FeishuInboundEvent? {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        let header = root["header"] as? [String: Any] ?? [:]
        let eventType = (header["event_type"] as? String) ?? (root["type"] as? String) ?? ""
        let eventID = (header["event_id"] as? String) ?? (root["uuid"] as? String) ?? UUID().uuidString
        let event = root["event"] as? [String: Any] ?? root

        if eventType == "im.message.receive_v1" {
            return parseMessageEvent(eventID: eventID, event: event)
        } else if eventType == "card.action.trigger" {
            return parseCardActionEvent(eventID: eventID, event: event)
        }
        return nil
    }

    private static func parseMessageEvent(eventID: String, event: [String: Any]) -> FeishuInboundEvent? {
        guard let message = event["message"] as? [String: Any],
              let messageID = message["message_id"] as? String else { return nil }
        let msgType = (message["message_type"] as? String) ?? (message["msg_type"] as? String) ?? ""
        let supportedTypes: Set<String> = ["text", "post", "image", "file", "audio", "merge_forward", "interactive"]
        guard supportedTypes.contains(msgType) else { return nil }

        let chatID = (message["chat_id"] as? String) ?? ""
        let chatType = (message["chat_type"] as? String) ?? ""
        let rootID = (message["root_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let parentID = (message["parent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        let sender = event["sender"] as? [String: Any]
        let senderType = (sender?["sender_type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if !senderType.isEmpty && senderType != "user" {
            return nil
        }
        let senderIDObj = sender?["sender_id"] as? [String: Any]
        let senderOpenID = (senderIDObj?["open_id"] as? String) ?? ""

        let rawMentions = (message["mentions"] as? [[String: Any]]) ?? []
        let mentions: [FeishuMessageMention] = rawMentions.compactMap { item in
            let key = (item["key"] as? String) ?? ""
            let idObj = item["id"] as? [String: Any]
            let openID = (idObj?["open_id"] as? String) ?? (item["open_id"] as? String) ?? ""
            let name = (item["name"] as? String) ?? ""
            guard !key.isEmpty || !openID.isEmpty || !name.isEmpty else { return nil }
            return FeishuMessageMention(key: key, openID: openID, name: name)
        }

        let rawContent = (message["content"] as? String) ?? ""
        let details = extractContentDetails(rawContent, msgType: msgType, messageID: messageID)
        let cleanedText = stripMentionPlaceholders(details.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty
                || !mentions.isEmpty
                || !details.imageKeys.isEmpty
                || !details.fileAttachments.isEmpty
                || msgType == "merge_forward"
                || details.embeddedPaneID != nil else {
            return nil
        }

        return .message(FeishuInboundMessage(
            eventID: eventID,
            messageID: messageID,
            rootID: rootID,
            parentID: parentID,
            chatID: chatID,
            chatType: chatType,
            senderOpenID: senderOpenID,
            text: cleanedText,
            mentions: mentions,
            msgType: msgType,
            embeddedPaneID: details.embeddedPaneID,
            imageKeys: details.imageKeys,
            fileAttachments: details.fileAttachments
        ))
    }

    private static func parseCardActionEvent(eventID: String, event: [String: Any]) -> FeishuInboundEvent? {
        let context = event["context"] as? [String: Any]
        let openMessageID = (context?["open_message_id"] as? String) ?? (event["open_message_id"] as? String) ?? ""
        let openChatID = (context?["open_chat_id"] as? String) ?? (event["open_chat_id"] as? String) ?? ""
        let op = event["operator"] as? [String: Any]
        let operatorOpenID = (op?["open_id"] as? String) ?? ""

        guard let action = event["action"] as? [String: Any] else { return nil }
        var valueMap = flattenJSONStringMap(action["value"], unwrapSingleContainer: false)
        if let option = action["option"] as? String, !option.isEmpty, valueMap["option"] == nil {
            valueMap["option"] = option
        }
        if let name = action["name"] as? String, !name.isEmpty, valueMap["_name"] == nil {
            valueMap["_name"] = name
        }

        let formMap = flattenJSONStringMap(action["form_value"], unwrapSingleContainer: true)
        guard !valueMap.isEmpty || !formMap.isEmpty else { return nil }
        return .cardAction(FeishuInboundCardAction(
            eventID: eventID,
            openMessageID: openMessageID,
            openChatID: openChatID,
            operatorOpenID: operatorOpenID,
            value: valueMap,
            formValue: formMap
        ))
    }

    private static func flattenJSONStringMap(_ raw: Any?, unwrapSingleContainer: Bool) -> [String: String] {
        let parsedDict: [String: Any]?
        if let dict = raw as? [String: Any] {
            parsedDict = dict
        } else if let str = raw as? String,
                  let data = str.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parsedDict = dict
        } else {
            parsedDict = nil
        }
        guard let outer = parsedDict, !outer.isEmpty else { return [:] }

        let target: [String: Any]
        if unwrapSingleContainer,
           outer.count == 1,
           let onlyKey = outer.keys.first,
           let wrapped = outer[onlyKey] as? [String: Any],
           wrapped.values.allSatisfy({ !($0 is [String: Any]) }) {
            target = wrapped
        } else {
            target = outer
        }

        var out: [String: String] = [:]
        for (key, val) in target {
            if let s = val as? String {
                out[key] = s
            } else if let n = val as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    out[key] = n.boolValue ? "1" : "0"
                } else {
                    out[key] = n.stringValue
                }
            } else if let b = val as? Bool {
                out[key] = b ? "1" : "0"
            } else if let arr = val as? [Any] {
                out[key] = arr.compactMap { item -> String? in
                    if let s = item as? String { return s }
                    if let n = item as? NSNumber { return n.stringValue }
                    return nil
                }.joined(separator: ",")
            }
        }
        return out
    }

    static func extractSnapshotFromMessageItems(
        _ items: [[String: Any]],
        rootMessageID: String
    ) -> FeishuQuotedMessageSnapshot? {
        guard !items.isEmpty else { return nil }
        let rootItem = items.first(where: { ($0["message_id"] as? String) == rootMessageID }) ?? items[0]
        let rootType = (rootItem["msg_type"] as? String) ?? (rootItem["message_type"] as? String) ?? "text"

        var detectedPaneID: UUID?
        var renderedBlocks: [String] = []
        var imageReferences: [FeishuImageReference] = []
        var seenImages = Set<FeishuImageReference>()
        var fileAttachments: [FeishuFileReference] = []
        var seenFiles = Set<FeishuFileReference>()

        for item in items {
            let itemID = (item["message_id"] as? String) ?? ""
            let msgType = (item["msg_type"] as? String) ?? (item["message_type"] as? String) ?? ""
            if msgType == "merge_forward" && itemID == rootMessageID && items.count > 1 {
                // Skip the outer placeholder shell ("合并转发消息") when child messages are present.
                continue
            }
            let bodyObj = item["body"] as? [String: Any]
            let rawContent = (bodyObj?["content"] as? String) ?? (item["content"] as? String) ?? ""
            let effectiveMessageID = itemID.isEmpty ? rootMessageID : itemID
            let details = extractContentDetails(rawContent, msgType: msgType, messageID: effectiveMessageID)
            if detectedPaneID == nil, let paneID = details.embeddedPaneID {
                detectedPaneID = paneID
            }
            for imageKey in details.imageKeys {
                let ref = FeishuImageReference(messageID: effectiveMessageID, imageKey: imageKey)
                if seenImages.insert(ref).inserted && imageReferences.count < FeishuInboundImageDownloader.defaultMaxImagesPerMessage {
                    imageReferences.append(ref)
                }
            }
            for fileRef in details.fileAttachments {
                if seenFiles.insert(fileRef).inserted && fileAttachments.count < FeishuInboundAttachmentDownloader.defaultMaxAttachmentsPerMessage {
                    fileAttachments.append(fileRef)
                }
            }
            let cleaned = stripMentionPlaceholders(details.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if cleaned == "合并转发消息" || cleaned == "请升级至最新版本客户端，以查看内容" {
                continue
            }
            renderedBlocks.append(cleaned)
        }

        let joined = renderedBlocks.joined(separator: "\n\n")
        let capped = joined.count > 4000 ? String(joined.prefix(4000)) + "\n…(truncated)" : joined
        return FeishuQuotedMessageSnapshot(
            messageID: rootMessageID,
            msgType: rootType,
            embeddedPaneID: detectedPaneID,
            extractedText: capped,
            imageReferences: imageReferences,
            fileAttachments: fileAttachments
        )
    }

    static func extractContentDetails(
        _ rawContent: String,
        msgType: String,
        messageID: String = ""
    ) -> (text: String, embeddedPaneID: UUID?, imageKeys: [String], fileAttachments: [FeishuFileReference]) {
        guard !rawContent.isEmpty else { return ("", nil, [], []) }
        let embeddedPaneID = extractEmbeddedFuguePaneID(from: rawContent)

        guard let data = rawContent.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (rawContent, embeddedPaneID, [], [])
        }

        if msgType == "image" {
            if let key = (json["image_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                return ("", embeddedPaneID, [key], [])
            }
            return ("", embeddedPaneID, [], [])
        }

        if msgType == "file" {
            if let key = (json["file_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                let name = (json["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let ref = FeishuFileReference(
                    messageID: messageID,
                    fileKey: key,
                    fileName: name?.isEmpty == false ? name : nil,
                    kind: .file
                )
                return ("", embeddedPaneID, [], [ref])
            }
            return ("", embeddedPaneID, [], [])
        }

        if msgType == "audio" {
            if let key = (json["file_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                let duration = (json["duration"] as? NSNumber)?.intValue
                let ref = FeishuFileReference(
                    messageID: messageID,
                    fileKey: key,
                    fileName: nil,
                    kind: .audio,
                    durationMs: duration
                )
                return ("", embeddedPaneID, [], [ref])
            }
            return ("", embeddedPaneID, [], [])
        }

        if let text = json["text"] as? String {
            return (text, embeddedPaneID, [], [])
        }

        if msgType == "post"
            || json["content"] is [[[String: Any]]]
            || json.values.contains(where: { ($0 as? [String: Any])?["content"] is [[[String: Any]]] }) {
            let postBody = selectPostBody(from: json)
            var lines: [String] = []
            var imageKeys: [String] = []
            var seenImageKeys = Set<String>()
            if let title = postBody["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(title.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if let contentRows = postBody["content"] as? [[[String: Any]]] {
                for row in contentRows {
                    var rowParts: [String] = []
                    for node in row {
                        let tag = node["tag"] as? String
                        if tag == "img",
                           let key = (node["image_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !key.isEmpty {
                            if seenImageKeys.insert(key).inserted
                                && imageKeys.count < FeishuInboundImageDownloader.defaultMaxImagesPerMessage {
                                imageKeys.append(key)
                            }
                            continue
                        }
                        if let t = node["text"] as? String {
                            rowParts.append(t)
                        } else if tag == "at" {
                            if let uid = node["user_id"] as? String, uid.hasPrefix("@_user_") {
                                rowParts.append(uid + " ")
                            } else if let name = node["user_name"] as? String {
                                rowParts.append("@\(name)")
                            }
                        }
                    }
                    let rowText = rowParts.joined()
                    if !rowText.isEmpty { lines.append(rowText) }
                }
            }
            return (lines.joined(separator: "\n"), embeddedPaneID, imageKeys, [])
        }

        if msgType == "interactive" || json["elements"] != nil || json["body"] != nil || json["header"] != nil {
            var fragments: [String] = []
            if let header = json["header"] as? [String: Any],
               let titleObj = header["title"] as? [String: Any],
               let titleText = titleObj["content"] as? String,
               !titleText.isEmpty {
                fragments.append(stripCardMarkup(titleText))
            }
            if let body = json["body"] as? [String: Any], let elements = body["elements"] as? [Any] {
                collectCardElementText(from: elements, into: &fragments)
            } else if let elements = json["elements"] as? [Any] {
                collectCardElementText(from: elements, into: &fragments)
            }
            return (fragments.joined(separator: "\n"), embeddedPaneID, [], [])
        }

        return ("", embeddedPaneID, [], [])
    }

    private static func selectPostBody(from json: [String: Any]) -> [String: Any] {
        if json["content"] is [[[String: Any]]] {
            return json
        }
        for preferredLocale in ["zh_cn", "en_us", "ja_jp"] {
            if let localized = json[preferredLocale] as? [String: Any],
               localized["content"] is [[[String: Any]]] {
                return localized
            }
        }
        for key in json.keys.sorted() {
            if let localized = json[key] as? [String: Any],
               localized["content"] is [[[String: Any]]] {
                return localized
            }
        }
        return [:]
    }

    private static func collectCardElementText(from nodes: [Any], into out: inout [String]) {
        for raw in nodes {
            if let nestedArr = raw as? [Any] {
                collectCardElementText(from: nestedArr, into: &out)
                continue
            }
            guard let dict = raw as? [String: Any] else { continue }
            if (dict["element_id"] as? String) == FeishuStreamingCardBuilder.mentionFooterElementID {
                continue
            }
            let tag = (dict["tag"] as? String) ?? ""
            if tag == "button" || tag == "select_static" || tag == "input" || tag == "checker" || tag == "hr" {
                continue
            }
            if (tag == "markdown" || tag == "plain_text" || tag == "lark_md"),
               let content = dict["content"] as? String {
                let cleaned = stripCardMarkup(content).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    out.append(cleaned)
                }
            } else if tag == "div",
                      let textObj = dict["text"] as? [String: Any],
                      let content = textObj["content"] as? String {
                let cleaned = stripCardMarkup(content).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    out.append(cleaned)
                }
            }
            if let children = dict["elements"] as? [Any] {
                collectCardElementText(from: children, into: &out)
            }
            if let columns = dict["columns"] as? [Any] {
                collectCardElementText(from: columns, into: &out)
            }
        }
    }

    private static let cardTextTagRegex: NSRegularExpression = compileStaticRegex(
        #"<text_tag[^>]*>([^<]*)</text_tag>"#
    )
    private static let cardFontTagRegex: NSRegularExpression = compileStaticRegex(
        #"</?font[^>]*>"#
    )
    private static let cardSentToLineRegex: NSRegularExpression = compileStaticRegex(
        #"^\s*(?:发送给：|Sent to\s*:?\s*)(?:<at\b[^>]*>[^<]*</at>\s*)+$"#,
        options: [.anchorsMatchLines]
    )
    private static let cardAtTagRegex: NSRegularExpression = compileStaticRegex(
        #"<at\b[^>]*>([^<]*)</at>"#
    )
    private static let embeddedPaneIDRegex: NSRegularExpression = compileStaticRegex(
        #"block:([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})"#
    )
    private static let mentionPlaceholderRegex: NSRegularExpression = compileStaticRegex(
        #"@_user_\d+\s*"#
    )

    static func stripCardMarkup(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var current = text
        if current.contains("<text_tag") {
            let ns = current as NSString
            current = cardTextTagRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[$1]"
            )
        }
        if current.contains("font") {
            let ns = current as NSString
            current = cardFontTagRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: ""
            )
        }
        if current.contains("<at") {
            let ns1 = current as NSString
            current = cardSentToLineRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns1.length),
                withTemplate: ""
            )
            let ns2 = current as NSString
            current = cardAtTagRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns2.length),
                withTemplate: "$1"
            )
        }
        return current
    }

    static func extractEmbeddedFuguePaneID(from rawContent: String) -> UUID? {
        guard rawContent.contains("block:") else { return nil }
        let ns = rawContent as NSString
        guard let match = embeddedPaneIDRegex.firstMatch(in: rawContent, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        let uuidPart = ns.substring(with: match.range(at: 1))
        return UUID(uuidString: uuidPart)
    }

    static func stripMentionPlaceholders(_ text: String) -> String {
        guard text.contains("@_user_") else { return text }
        let ns = text as NSString
        return mentionPlaceholderRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
    }
}

// MARK: - Feishu Long-Connection WebSocket Client

enum FeishuConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting(String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .disconnected: return L("Disconnected")
        case .connecting: return L("Connecting…")
        case .connected: return L("Connected")
        case .reconnecting: return L("Reconnecting…")
        case .failed: return L("Connection failed")
        }
    }
}

/// Abstraction over Feishu's long-connection WebSocket transport for testability and decoupling.
protocol FeishuLongConnectionTransport: AnyObject, Sendable {
    var onStateChange: (@Sendable (FeishuConnectionState) -> Void)? { get set }
    var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)? { get set }
    func start(preferences: FeishuBridgePreferences)
    func stop()
}

final class FeishuLongConnectionClient: FeishuLongConnectionTransport, @unchecked Sendable {
    static let defaultCardActionAckBudgetSeconds: TimeInterval = 2.6

    private struct Callbacks {
        var onStateChange: (@Sendable (FeishuConnectionState) -> Void)?
        var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)?
    }

    private struct ConnectionState {
        var loopTask: Task<Void, Never>?
        var activeWebSocket: URLSessionWebSocketTask?
        var activeRunID: UInt64 = 0
        var isRunning = false
    }

    private struct HeartbeatState {
        var pingInterval: TimeInterval
        var lastActivityUptime: TimeInterval
        var awaitingPongSince: TimeInterval?
    }

    private let callbacks = OSAllocatedUnfairLock(initialState: Callbacks())
    private let state = OSAllocatedUnfairLock(initialState: ConnectionState())
    private let session: URLSession
    private let pongTimeoutOverride: TimeInterval?
    var urlSessionForTesting: URLSession { session }

    var onStateChange: (@Sendable (FeishuConnectionState) -> Void)? {
        get { callbacks.withLock { $0.onStateChange } }
        set { callbacks.withLock { $0.onStateChange = newValue } }
    }

    var onInboundEvent: (@Sendable (FeishuInboundEvent) async -> [String: Any]?)? {
        get { callbacks.withLock { $0.onInboundEvent } }
        set { callbacks.withLock { $0.onInboundEvent = newValue } }
    }

    init(session: URLSession? = nil, pongTimeoutOverride: TimeInterval? = nil) {
        self.pongTimeoutOverride = pongTimeoutOverride
        if let session {
            self.session = session
        } else {
            self.session = URLSession(
                configuration: FeishuURLSessions.makeEphemeralConfiguration(
                    requestTimeout: 15,
                    waitsForConnectivity: true,
                    maxConnectionsPerHost: 2
                )
            )
        }
    }

    deinit {
        stop()
        session.invalidateAndCancel()
    }

    func start(preferences: FeishuBridgePreferences) {
        let shouldStart = preferences.enabled && preferences.hasCredentials
        let session = self.session
        let pongTimeoutOverride = self.pongTimeoutOverride

        let (previousTask, previousWS): (Task<Void, Never>?, URLSessionWebSocketTask?) = state.withLock { s in
            let prevTask = s.loopTask
            let prevWS = s.activeWebSocket
            s.loopTask = nil
            s.activeWebSocket = nil
            s.activeRunID &+= 1
            let runID = s.activeRunID
            s.isRunning = shouldStart
            if shouldStart {
                s.loopTask = Task<Void, Never> { [weak self] in
                    await Self.runConnectionLoop(
                        clientProvider: { [weak self] in self },
                        session: session,
                        preferences: preferences,
                        runID: runID,
                        pongTimeoutOverride: pongTimeoutOverride
                    )
                }
            }
            return (prevTask, prevWS)
        }

        previousTask?.cancel()
        previousWS?.cancel(with: .normalClosure, reason: nil)
        if !shouldStart {
            onStateChange?(.disconnected)
        }
    }

    private func isCurrentRun(_ runID: UInt64) -> Bool {
        state.withLock { $0.isRunning && $0.activeRunID == runID }
    }

    private func storeActiveWebSocketIfCurrent(_ wsTask: URLSessionWebSocketTask, runID: UInt64) -> Bool {
        state.withLock { s in
            guard s.isRunning, s.activeRunID == runID, !Task.isCancelled else { return false }
            s.activeWebSocket = wsTask
            return true
        }
    }

    private func clearActiveWebSocketIfMatching(_ wsTask: URLSessionWebSocketTask) {
        state.withLock { s in
            if s.activeWebSocket === wsTask {
                s.activeWebSocket = nil
            }
        }
    }

    func stop() {
        let (task, ws): (Task<Void, Never>?, URLSessionWebSocketTask?) = state.withLock { s in
            let prevTask = s.loopTask
            let prevWS = s.activeWebSocket
            s.loopTask = nil
            s.activeWebSocket = nil
            s.activeRunID &+= 1
            s.isRunning = false
            return (prevTask, prevWS)
        }
        task?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
    }

    private static func runConnectionLoop(
        clientProvider: @escaping @Sendable () -> FeishuLongConnectionClient?,
        session: URLSession,
        preferences: FeishuBridgePreferences,
        runID: UInt64,
        pongTimeoutOverride: TimeInterval?
    ) async {
        var attempt = 0
        let assembler = FeishuFragmentAssembler()

        func isCurrent() -> Bool {
            clientProvider()?.isCurrentRun(runID) == true
        }

        func emitState(_ state: FeishuConnectionState) {
            guard let client = clientProvider(), client.isCurrentRun(runID) else { return }
            client.onStateChange?(state)
        }

        while !Task.isCancelled, isCurrent() {
            emitState(attempt == 0 ? .connecting : .reconnecting("Attempt \(attempt + 1)"))
            do {
                let bootstrap = try await fetchEndpoint(session: session, preferences: preferences)
                guard !Task.isCancelled, isCurrent() else { break }

                let wsTask = session.webSocketTask(with: bootstrap.url)
                guard clientProvider()?.storeActiveWebSocketIfCurrent(wsTask, runID: runID) == true else {
                    wsTask.cancel(with: .normalClosure, reason: nil)
                    break
                }
                defer {
                    wsTask.cancel(with: .normalClosure, reason: nil)
                    clientProvider()?.clearActiveWebSocketIfMatching(wsTask)
                }
                wsTask.resume()

                // Verify the first ping succeeds. Leave `lastActivityUptime = 0` until an actual
                // inbound frame arrives so the initial pong watchdog detects dead sockets promptly.
                let heartbeat = OSAllocatedUnfairLock(initialState: HeartbeatState(
                    pingInterval: max(15, bootstrap.pingInterval),
                    lastActivityUptime: 0,
                    awaitingPongSince: nil
                ))
                let initialPingSentAt = heartbeat.withLock { hb -> TimeInterval in
                    let now = ProcessInfo.processInfo.systemUptime
                    hb.awaitingPongSince = now
                    return now
                }
                try await sendPing(wsTask: wsTask, serviceID: bootstrap.serviceID)
                guard !Task.isCancelled, isCurrent() else { break }
                FeishuBridgeLogger.transport.info("Feishu long-connection connected (serviceID=\(bootstrap.serviceID))")
                emitState(.connected)
                attempt = 0

                let serviceID = bootstrap.serviceID
                let pingTask = Task {
                    var cycleStart = initialPingSentAt
                    while !Task.isCancelled {
                        let (interval, pongTimeout, awaitingSince) = heartbeat.withLock { hb -> (TimeInterval, TimeInterval, TimeInterval?) in
                            let effInterval = max(15, hb.pingInterval)
                            let effTimeout = pongTimeoutOverride ?? min(30.0, max(10.0, effInterval / 3.0))
                            return (effInterval, effTimeout, hb.awaitingPongSince)
                        }
                        // Check initial/outstanding pong deadline before waiting the remainder of the ping interval.
                        if let sentAt = awaitingSince {
                            let elapsed = ProcessInfo.processInfo.systemUptime - sentAt
                            let waitSeconds = max(0.05, pongTimeout - elapsed)
                            try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
                            if Task.isCancelled { break }
                            let timedOut = heartbeat.withLock { hb -> Bool in
                                guard let pendingSentAt = hb.awaitingPongSince else { return false }
                                return (ProcessInfo.processInfo.systemUptime - pendingSentAt) >= pongTimeout
                                    && hb.lastActivityUptime < pendingSentAt
                            }
                            if timedOut {
                                FeishuBridgeLogger.transport.warning("Feishu WebSocket pong timeout after \(pongTimeout, format: .fixed(precision: 1))s; reconnecting")
                                wsTask.cancel(with: .goingAway, reason: Data("pong timeout".utf8))
                                break
                            }
                        }

                        // Subtract time already spent waiting on the pong deadline so ping cadence matches `interval`.
                        let elapsedInCycle = max(0, ProcessInfo.processInfo.systemUptime - cycleStart)
                        let remainingSleep = max(0.05, interval - elapsedInCycle)
                        try? await Task.sleep(nanoseconds: UInt64(remainingSleep * 1_000_000_000))
                        if Task.isCancelled { break }

                        cycleStart = heartbeat.withLock { hb -> TimeInterval in
                            let now = ProcessInfo.processInfo.systemUptime
                            hb.awaitingPongSince = now
                            return now
                        }
                        do {
                            try await Self.sendPing(wsTask: wsTask, serviceID: serviceID)
                        } catch {
                            FeishuBridgeLogger.transport.warning("Feishu WebSocket ping send failed: \(error.localizedDescription, privacy: .public)")
                            wsTask.cancel(with: .goingAway, reason: nil)
                            break
                        }
                    }
                }
                defer { pingTask.cancel() }

                while !Task.isCancelled, isCurrent() {
                    let message = try await wsTask.receive()
                    guard !Task.isCancelled, isCurrent() else { break }
                    let rawData: Data
                    switch message {
                    case .data(let d): rawData = d
                    case .string(let s): rawData = Data(s.utf8)
                    @unknown default: continue
                    }

                    let frame: FeishuFrame
                    do {
                        frame = try FeishuFrameCodec.decode(rawData)
                    } catch {
                        FeishuBridgeLogger.transport.debug("Dropped undecodable Feishu WS frame: \(error.localizedDescription, privacy: .public)")
                        continue
                    }

                    let nowUptime = ProcessInfo.processInfo.systemUptime
                    if frame.method == 0, frame.header("type") == "pong" {
                        let updatedInterval = Self.parsePongPingInterval(from: frame.payload)
                        heartbeat.withLock { hb in
                            hb.lastActivityUptime = nowUptime
                            hb.awaitingPongSince = nil
                            if let updatedInterval {
                                hb.pingInterval = max(15, updatedInterval)
                            }
                        }
                        continue
                    }

                    heartbeat.withLock { hb in
                        hb.lastActivityUptime = nowUptime
                        hb.awaitingPongSince = nil
                    }

                    if frame.method == 1, frame.header("type") == "event", let payload = frame.payload {
                        let sum = Int(frame.header("sum") ?? "1") ?? 1
                        let seq = Int(frame.header("seq") ?? "0") ?? 0
                        let msgID = frame.header("message_id")
                        guard let fullPayload = assembler.ingest(messageID: msgID, sum: sum, seq: seq, payload: payload) else {
                            continue
                        }
                        guard let event = FeishuInboundParser.parse(payload: fullPayload) else {
                            do {
                                try await sendAck(wsTask: wsTask, original: frame, responsePayload: nil)
                            } catch {
                                FeishuBridgeLogger.transport.warning("Failed to ACK ignored Feishu event frame: \(error.localizedDescription, privacy: .public)")
                            }
                            continue
                        }

                        // Decouple slow event handlers from the WS receive loop so pongs and subsequent frames
                        // are never blocked and Feishu's 3-second ACK SLA is reliably met.
                        let handler = clientProvider()?.onInboundEvent
                        switch event {
                        case .message:
                            do {
                                try await sendAck(wsTask: wsTask, original: frame, responsePayload: nil)
                            } catch {
                                FeishuBridgeLogger.transport.warning("Failed to ACK Feishu message frame: \(error.localizedDescription, privacy: .public)")
                            }
                            if let handler {
                                Task {
                                    _ = await handler(event)
                                }
                            }
                        case .cardAction:
                            if let handler {
                                Task {
                                    let responseToast = await Self.invokeCardActionWithinSLA(
                                        event: event,
                                        handler: handler,
                                        budgetSeconds: Self.defaultCardActionAckBudgetSeconds
                                    )
                                    let customRespData: Data?
                                    if let responseToast {
                                        do {
                                            customRespData = try JSONSerialization.data(withJSONObject: responseToast)
                                        } catch {
                                            FeishuBridgeLogger.transport.warning("Failed to encode card action ACK toast: \(error.localizedDescription, privacy: .public)")
                                            customRespData = nil
                                        }
                                    } else {
                                        customRespData = nil
                                    }
                                    do {
                                        try await Self.sendAck(wsTask: wsTask, original: frame, responsePayload: customRespData)
                                    } catch {
                                        FeishuBridgeLogger.transport.warning("Failed to ACK Feishu card action frame: \(error.localizedDescription, privacy: .public)")
                                    }
                                }
                            } else {
                                do {
                                    try await sendAck(wsTask: wsTask, original: frame, responsePayload: nil)
                                } catch {
                                    FeishuBridgeLogger.transport.warning("Failed to ACK unhandled Feishu card action frame: \(error.localizedDescription, privacy: .public)")
                                }
                            }
                        }
                    }
                }
            } catch {
                if Task.isCancelled || !isCurrent() { break }
                attempt += 1
                let detail = error.localizedDescription
                FeishuBridgeLogger.transport.warning("Feishu long-connection loop error (attempt=\(attempt)): \(detail, privacy: .public)")
                emitState(attempt <= 1 ? .failed(detail) : .reconnecting(detail))
                let delaySeconds = min(30.0, pow(2.0, Double(min(attempt, 5))))
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
        }
    }

    private static func parsePongPingInterval(from payload: Data?) -> TimeInterval? {
        guard let payload, !payload.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        if let pingInterval = json["PingInterval"] as? Int, pingInterval > 0 {
            return TimeInterval(pingInterval)
        }
        if let clientConfig = json["ClientConfig"] as? [String: Any],
           let pingInterval = clientConfig["PingInterval"] as? Int, pingInterval > 0 {
            return TimeInterval(pingInterval)
        }
        return nil
    }

    static func invokeCardActionWithinSLA(
        event: FeishuInboundEvent,
        handler: @escaping @Sendable (FeishuInboundEvent) async -> [String: Any]?,
        budgetSeconds: TimeInterval
    ) async -> [String: Any]? {
        // Race the handler against the ACK SLA budget using a resumed-once continuation instead of
        // `withTaskGroup` so slow handlers cannot stall the ACK past Feishu's 3-second deadline
        // and are not cancelled mid-side-effect if they finish slightly after the ACK.
        let budgetNanos = UInt64(max(0.05, budgetSeconds) * 1_000_000_000)
        return await withCheckedContinuation { continuation in
            struct RaceState {
                var resumed = false
                var timerTask: Task<Void, Never>?
            }
            let race = OSAllocatedUnfairLock(initialState: RaceState())
            @Sendable func complete(_ result: [String: Any]?) {
                let (shouldResume, timer): (Bool, Task<Void, Never>?) = race.withLock { s in
                    guard !s.resumed else { return (false, nil) }
                    s.resumed = true
                    let t = s.timerTask
                    s.timerTask = nil
                    return (true, t)
                }
                timer?.cancel()
                if shouldResume {
                    continuation.resume(returning: result)
                }
            }

            let timerTask = Task {
                try? await Task.sleep(nanoseconds: budgetNanos)
                complete(nil)
            }
            race.withLock { s in
                if s.resumed {
                    timerTask.cancel()
                } else {
                    s.timerTask = timerTask
                }
            }

            Task {
                let result = await handler(event)
                complete(result)
            }
        }
    }

    private struct BootstrapResult {
        let url: URL
        let serviceID: Int32
        let pingInterval: TimeInterval
    }

    private static func fetchEndpoint(
        session: URLSession,
        preferences: FeishuBridgePreferences
    ) async throws -> BootstrapResult {
        let url = try FeishuEndpoint.wsEndpoint(domain: preferences.domain)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("zh", forHTTPHeaderField: "locale")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "AppID": preferences.trimmedAppID,
            "AppSecret": preferences.trimmedAppSecret,
            "ClientAssertion": ""
        ])

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw FeishuBridgeError.httpFailure(status, String(decoding: data.prefix(200), as: UTF8.self))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FeishuBridgeError.apiError(-1, "Invalid endpoint bootstrap JSON")
        }
        let code = (json["code"] as? Int) ?? -1
        guard code == 0,
              let dataObj = json["data"] as? [String: Any],
              let urlString = (dataObj["URL"] as? String) ?? (dataObj["url"] as? String),
              let wsURL = URL(string: urlString) else {
            let msg = (json["msg"] as? String) ?? "Failed to acquire WebSocket endpoint"
            throw FeishuBridgeError.apiError(code, msg)
        }
        let components = URLComponents(url: wsURL, resolvingAgainstBaseURL: false)
        let serviceStr = components?.queryItems?.first(where: { $0.name == "service_id" })?.value ?? "0"
        let serviceID = Int32(serviceStr) ?? 0
        let clientConfig = dataObj["ClientConfig"] as? [String: Any]
        let pingInterval = TimeInterval((clientConfig?["PingInterval"] as? Int) ?? 90)
        return BootstrapResult(url: wsURL, serviceID: serviceID, pingInterval: pingInterval)
    }

    private static func sendPing(wsTask: URLSessionWebSocketTask, serviceID: Int32) async throws {
        let frame = FeishuFrame(
            sequenceID: 0,
            logID: 0,
            service: serviceID,
            method: 0,
            headers: [FeishuFrameHeader(key: "type", value: "ping")],
            payloadEncoding: nil,
            payloadType: nil,
            payload: nil,
            logIDNew: nil
        )
        let encoded = FeishuFrameCodec.encode(frame)
        try await wsTask.send(.data(encoded))
    }

    private static func sendAck(wsTask: URLSessionWebSocketTask, original: FeishuFrame, responsePayload: Data?) async throws {
        var ackBody: [String: Any] = ["code": 200]
        if let responsePayload, !responsePayload.isEmpty {
            ackBody["data"] = responsePayload.base64EncodedString()
        }
        let ackData = try JSONSerialization.data(withJSONObject: ackBody)
        var ackFrame = original
        ackFrame.setHeader("biz_rt", "1")
        ackFrame.payload = ackData
        let encoded = FeishuFrameCodec.encode(ackFrame)
        try await wsTask.send(.data(encoded))
    }
}
