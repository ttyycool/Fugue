import Foundation
import FugueConfigurationValue
import FugueControlProtocol

/// Handles proactive `fugue feishu send|title|chats|status` local-control commands on `@MainActor`,
/// routing messages & attachments cleanly without accidentally replying back into another pane's thread.
@MainActor
enum FeishuProactiveSendService {
    /// Target raw Markdown UTF-8 byte budget per proactive Card 2.0 chunk before verifying encoded JSON <= `FeishuStreamingCardBuilder.maxEncodedCardBytes` (29,500 B).
    nonisolated static let maxCardMarkdownChunkBytes = 20_000
    /// Per-message UTF-8 byte budget for proactive `--text` messages (well within Feishu's 150 KB text JSON cap).
    nonisolated static let maxTextMessageChunkBytes = 20_000

    struct TargetResolution: Equatable {
        enum DeliveryMode: Equatable {
            case topLevel(receiveID: String, receiveIDType: String)
            case reply(messageID: String, inThread: Bool)
        }

        var mode: DeliveryMode
        var resolvedChatID: String?
        var resolvedReceiveIDType: String?
    }

    static func handle(
        subcommand: String,
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        switch subcommand.lowercased() {
        case "status":
            return statusPayload(paneID: paneID, coordinator: coordinator)
        case "chats":
            return try await chatsPayload(coordinator: coordinator)
        case "send":
            return try await sendPayload(args: args, paneID: paneID, coordinator: coordinator)
        case "title":
            return try await updateTopicTitlePayload(args: args, paneID: paneID, coordinator: coordinator)
        case "route":
            return try await routePayload(args: args, paneID: paneID, coordinator: coordinator)
        default:
            throw LocalControlFailure("Use fugue feishu send|title|route|chats|status", code: .badRequest)
        }
    }

    // MARK: - Route

    /// `fugue feishu route [--chat CHAT_ID | --clear]`: routes the pane's topics to a group, stops
    /// routing it, or (with neither) reports its route and topic.
    static func routePayload(
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        guard let paneID else {
            throw LocalControlFailure("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK", code: .badRequest)
        }
        if case .bool(true)? = args["clear"] {
            return try await coordinator.clearRoute(ofPane: paneID)
        }
        if let rawChat = stringArg(args, "chat_id") {
            let chat = try await coordinator.validatePaneRouteChat(rawChat)
            return try await coordinator.routePane(paneID, to: chat)
        }
        guard coordinator.syncEngine.locatePane(paneID) != nil else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        return try await coordinator.routeStatus(ofPane: paneID)
    }

    // MARK: - Status

    static func statusPayload(paneID: UUID?, coordinator: FeishuBridgeCoordinator) -> [String: Any] {
        let prefs = coordinator.preferences
        var out: [String: Any] = [
            "enabled": prefs.enabled,
            "configured": prefs.isConfigured,
            "has_credentials": prefs.hasCredentials,
            "connection_state": connectionStateName(coordinator.connectionState),
            "domain": prefs.domain.rawValue,
            "target_id": prefs.trimmedTargetID,
            "target_type": prefs.effectiveReceiveIDType.rawValue,
            "bound_topics_count": coordinator.topicStore.boundTopics.count,
            "discovered_chats_count": coordinator.discoveredChats.count,
        ]
        if let botName = coordinator.botDisplayName, !botName.isEmpty {
            out["bot_name"] = botName
        }
        if let botOpenID = coordinator.botOpenID, !botOpenID.isEmpty {
            out["bot_open_id"] = botOpenID
        }
        if let paneID, let binding = coordinator.topicStore.binding(for: paneID) {
            var paneTopic: [String: Any] = [
                "pane_id": paneID.uuidString,
                "root_message_id": binding.rootMessageID,
                "layout": binding.layout(forRoot: binding.rootMessageID).rawValue,
            ]
            if let chatID = binding.chatID(forRoot: binding.rootMessageID), !chatID.isEmpty {
                paneTopic["chat_id"] = chatID
            }
            if let chatType = binding.chatType(forRoot: binding.rootMessageID), !chatType.isEmpty {
                paneTopic["chat_type"] = chatType
            }
            out["current_pane_topic"] = paneTopic
        }
        return out
    }

    // MARK: - Chats

    static func chatsPayload(coordinator: FeishuBridgeCoordinator) async throws -> [String: Any] {
        let prefs = coordinator.preferences
        guard prefs.hasCredentials else {
            throw LocalControlFailure("Feishu bot credentials are not configured", code: .permissionDenied)
        }
        let liveChats: [FeishuDiscoveredChat]
        do {
            let fetched = try await coordinator.messaging.listChats(preferences: prefs, limit: 100)
            liveChats = fetched.isEmpty ? coordinator.discoveredChats : fetched
        } catch {
            if !coordinator.discoveredChats.isEmpty {
                liveChats = coordinator.discoveredChats
            } else {
                throw LocalControlFailure(error.localizedDescription, code: .internalError)
            }
        }
        let rows: [[String: Any]] = liveChats.map { chat in
            [
                "chat_id": chat.id,
                "name": chat.name,
            ]
        }
        return [
            "chats": rows,
            "count": rows.count,
        ]
    }

    // MARK: - Send

    static func resolveTarget(
        chatID: String?,
        openID: String?,
        replyTo: String?,
        topLevel: Bool,
        noQuote: Bool,
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) throws -> TargetResolution {
        let prefs = coordinator.preferences
        let cleanChat = chatID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanOpenID = openID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanReplyTo = replyTo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let forceTopLevel = topLevel || noQuote

        if !cleanChat.isEmpty && !cleanOpenID.isEmpty {
            throw LocalControlFailure("Specify either --chat or --open-id, not both", code: .badRequest)
        }

        // 1. Explicit external target (--chat or --open-id): NEVER fall back to current pane's bound thread.
        if !cleanChat.isEmpty {
            if !cleanReplyTo.isEmpty && !forceTopLevel {
                return TargetResolution(
                    mode: .reply(messageID: cleanReplyTo, inThread: false),
                    resolvedChatID: cleanChat,
                    resolvedReceiveIDType: FeishuReceiveIDType.chatID.rawValue
                )
            }
            return TargetResolution(
                mode: .topLevel(receiveID: cleanChat, receiveIDType: FeishuReceiveIDType.chatID.rawValue),
                resolvedChatID: cleanChat,
                resolvedReceiveIDType: FeishuReceiveIDType.chatID.rawValue
            )
        }
        if !cleanOpenID.isEmpty {
            if !cleanReplyTo.isEmpty && !forceTopLevel {
                return TargetResolution(
                    mode: .reply(messageID: cleanReplyTo, inThread: false),
                    resolvedChatID: cleanOpenID,
                    resolvedReceiveIDType: FeishuReceiveIDType.openID.rawValue
                )
            }
            return TargetResolution(
                mode: .topLevel(receiveID: cleanOpenID, receiveIDType: FeishuReceiveIDType.openID.rawValue),
                resolvedChatID: cleanOpenID,
                resolvedReceiveIDType: FeishuReceiveIDType.openID.rawValue
            )
        }

        // 2. Explicit --reply-to without explicit chat/open-id.
        if !cleanReplyTo.isEmpty && !forceTopLevel {
            let matchesTopicRoot = coordinator.topicStore.boundTopics.values.contains { $0.isKnownRootMessageID(cleanReplyTo) }
            return TargetResolution(
                mode: .reply(messageID: cleanReplyTo, inThread: matchesTopicRoot),
                resolvedChatID: nil,
                resolvedReceiveIDType: nil
            )
        }

        // 3. Inherited pane's bound Feishu topic or flat group.
        if let paneID, let binding = coordinator.topicStore.binding(for: paneID) {
            let rootID = binding.rootMessageID
            let layout = binding.layout(forRoot: rootID)
            let boundChatID = binding.chatID(forRoot: rootID)
            let boundChatType = binding.chatType(forRoot: rootID)

            if !forceTopLevel && layout == .topic && !rootID.isEmpty {
                return TargetResolution(
                    mode: .reply(messageID: rootID, inThread: true),
                    resolvedChatID: boundChatID,
                    resolvedReceiveIDType: boundChatID != nil ? FeishuReceiveIDType.chatID.rawValue : nil
                )
            }
            if let boundChatID, !boundChatID.isEmpty {
                return TargetResolution(
                    mode: .topLevel(receiveID: boundChatID, receiveIDType: FeishuReceiveIDType.chatID.rawValue),
                    resolvedChatID: boundChatID,
                    resolvedReceiveIDType: FeishuReceiveIDType.chatID.rawValue
                )
            }
            if boundChatType == "p2p", !prefs.trimmedOwnerOpenID.isEmpty {
                return TargetResolution(
                    mode: .topLevel(receiveID: prefs.trimmedOwnerOpenID, receiveIDType: FeishuReceiveIDType.openID.rawValue),
                    resolvedChatID: prefs.trimmedOwnerOpenID,
                    resolvedReceiveIDType: FeishuReceiveIDType.openID.rawValue
                )
            }
        }

        // 4. Bot's default configured target.
        let defaultTarget = prefs.trimmedTargetID
        guard !defaultTarget.isEmpty else {
            throw LocalControlFailure("No Feishu target configured; pass --chat CHAT_ID or --open-id OPEN_ID", code: .badRequest)
        }
        return TargetResolution(
            mode: .topLevel(receiveID: defaultTarget, receiveIDType: prefs.effectiveReceiveIDType.rawValue),
            resolvedChatID: defaultTarget,
            resolvedReceiveIDType: prefs.effectiveReceiveIDType.rawValue
        )
    }

    /// True when `resolution` posts directly into the same Feishu conversation/thread where
    /// `binding` currently streams terminal segment cards (`.topic` thread reply on a known root,
    /// or `.flat` top-level/quoted message in the bound flat chat/DM). External sends (`--chat`,
    /// `--open-id`, `--top-level` outside a `.topic` thread) return `false`.
    static func targetsBoundConversation(
        resolution: TargetResolution,
        binding: FeishuTopicBinding,
        preferences: FeishuBridgePreferences
    ) -> Bool {
        let root = binding.rootMessageID
        let layout = binding.layout(forRoot: root)
        if layout == .topic {
            guard case .reply(let replyMessageID, let inThread) = resolution.mode,
                  inThread,
                  !replyMessageID.isEmpty else {
                return false
            }
            return binding.isKnownRootMessageID(replyMessageID)
        }
        let boundReceiveID: String = {
            if let chatID = binding.chatID(forRoot: root), !chatID.isEmpty {
                return chatID
            }
            if binding.chatType(forRoot: root) == "p2p", !preferences.trimmedOwnerOpenID.isEmpty {
                return preferences.trimmedOwnerOpenID
            }
            return preferences.trimmedTargetID
        }()
        switch resolution.mode {
        case .topLevel(let receiveID, _):
            return !boundReceiveID.isEmpty && receiveID == boundReceiveID
        case .reply(let replyMessageID, let inThread):
            guard !inThread else { return false }
            if !replyMessageID.isEmpty && binding.matchesMessageID(replyMessageID) {
                return true
            }
            if !boundReceiveID.isEmpty, let resolvedChatID = resolution.resolvedChatID {
                return resolvedChatID == boundReceiveID
            }
            return false
        }
    }

    static func sendPayload(
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        let prefs = coordinator.preferences
        guard prefs.hasCredentials else {
            throw LocalControlFailure("Feishu bot credentials are not configured", code: .permissionDenied)
        }

        let text = stringArg(args, "text")?.trimmingCharacters(in: .newlines) ?? ""
        let title = stringArg(args, "title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modeRaw = (stringArg(args, "mode") ?? "card").lowercased()
        let useTextMode = (modeRaw == "text") && (title?.isEmpty != false)
        let chatID = stringArg(args, "chat_id")
        let openID = stringArg(args, "open_id")
        let replyTo = stringArg(args, "reply_to")
        let topLevel = boolArg(args, "top_level")
        let noQuote = boolArg(args, "no_quote")
        let mentions = stringArrayArg(args, "mentions")
        let imagePaths = stringArrayArg(args, "images")
        let filePaths = stringArrayArg(args, "files")

        guard !text.isEmpty || !(title?.isEmpty ?? true) || !imagePaths.isEmpty || !filePaths.isEmpty else {
            throw LocalControlFailure("Provide message text, --image, or --file", code: .badRequest)
        }

        // Validate attachment paths exist before sending anything.
        let imageURLs = try validateLocalFiles(imagePaths, label: "image")
        let fileURLs = try validateLocalFiles(filePaths, label: "file")

        // Silent scheduled panes stay unbound until their first topic-targeted `fugue feishu send`.
        let cleanChat = chatID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanOpenID = openID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanReplyTo = replyTo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let paneID,
           cleanChat.isEmpty,
           cleanOpenID.isEmpty,
           cleanReplyTo.isEmpty,
           !topLevel,
           !noQuote,
           coordinator.topicStore.binding(for: paneID) == nil,
           coordinator.hasPendingSilentScheduledTopic(for: paneID) {
            do {
                _ = try await coordinator.materializeSilentScheduledTopic(for: paneID)
            } catch let failure as LocalControlFailure {
                throw failure
            } catch {
                throw LocalControlFailure(error.localizedDescription, code: .internalError)
            }
        }

        let resolution = try resolveTarget(
            chatID: chatID,
            openID: openID,
            replyTo: replyTo,
            topLevel: topLevel,
            noQuote: noQuote,
            paneID: paneID,
            coordinator: coordinator
        )

        let boundSplitPaneID: UUID? = {
            guard let paneID,
                  let binding = coordinator.topicStore.binding(for: paneID),
                  targetsBoundConversation(resolution: resolution, binding: binding, preferences: prefs) else {
                return nil
            }
            return paneID
        }()
        var lockedPaneID: UUID? = nil
        if let boundSplitPaneID {
            let acquired = await coordinator.topicStore.waitForPaneIdleAndLock(
                boundSplitPaneID,
                holder: "proactiveSend",
                timeout: coordinator.topicStore.inboundPaneLockTimeout
            )
            if acquired {
                lockedPaneID = boundSplitPaneID
            }
        }

        var sentMessageIDs: [String] = []
        var uploadedImages: [[String: String]] = []
        var uploadedFiles: [[String: String]] = []

        let sendError: Error?
        do {
            // 1. Send text or Card 2.0 body (splitting sequentially if it exceeds single message/card limits).
            if !text.isEmpty || !(title?.isEmpty ?? true) {
                if useTextMode {
                    let mentionPrefix = mentions.compactMap { id -> String? in
                        guard let clean = FeishuStreamingCardBuilder.sanitizedMentionOpenID(id) else { return nil }
                        return "<at user_id=\"\(clean)\"></at>"
                    }.joined(separator: " ")
                    let finalText = mentionPrefix.isEmpty ? text : "\(mentionPrefix) \(text)"
                    let textChunks = splitBodyForDelivery(
                        finalText,
                        maxChunkUTF8Bytes: maxTextMessageChunkBytes,
                        preserveCodeFences: false
                    )
                    for (index, chunk) in textChunks.enumerated() {
                        let msgID: String
                        do {
                            switch resolution.mode {
                            case .topLevel(let receiveID, let receiveIDType):
                                msgID = try await coordinator.messaging.sendTextMessage(
                                    text: chunk,
                                    receiveID: receiveID,
                                    receiveIDType: receiveIDType,
                                    replyToMessageID: nil,
                                    inThread: false,
                                    preferences: prefs
                                )
                            case .reply(let replyMessageID, let inThread):
                                msgID = try await coordinator.messaging.sendTextMessage(
                                    text: chunk,
                                    receiveID: "",
                                    receiveIDType: "",
                                    replyToMessageID: replyMessageID,
                                    inThread: inThread,
                                    preferences: prefs
                                )
                            }
                        } catch {
                            if textChunks.count > 1 && index > 0 {
                                throw partialChunkFailure(
                                    failedIndex: index,
                                    totalChunks: textChunks.count,
                                    sentMessageIDs: sentMessageIDs,
                                    underlyingError: error
                                )
                            }
                            throw error
                        }
                        if !msgID.isEmpty {
                            sentMessageIDs.append(msgID)
                        }
                    }
                } else {
                    let cardChunks = try buildProactiveCardChunks(
                        title: title,
                        markdown: text,
                        mentionOpenIDs: mentions
                    )
                    for (index, cardData) in cardChunks.enumerated() {
                        let msgID: String
                        do {
                            switch resolution.mode {
                            case .topLevel(let receiveID, let receiveIDType):
                                msgID = try await coordinator.messaging.postCard(
                                    cardData: cardData,
                                    preferences: prefs,
                                    receiveIDOverride: receiveID,
                                    receiveIDTypeOverride: receiveIDType
                                )
                            case .reply(let replyMessageID, let inThread):
                                msgID = try await coordinator.messaging.replyCard(
                                    messageID: replyMessageID,
                                    cardData: cardData,
                                    inThread: inThread,
                                    preferences: prefs
                                )
                            }
                        } catch {
                            if cardChunks.count > 1 && index > 0 {
                                throw partialChunkFailure(
                                    failedIndex: index,
                                    totalChunks: cardChunks.count,
                                    sentMessageIDs: sentMessageIDs,
                                    underlyingError: error
                                )
                            }
                            throw error
                        }
                        if !msgID.isEmpty {
                            sentMessageIDs.append(msgID)
                        }
                    }
                }
            }

            // 2. Upload and send images.
            for imageURL in imageURLs {
                let imageKey = try await coordinator.messaging.uploadImage(fileURL: imageURL, preferences: prefs)
                let msgID: String
                switch resolution.mode {
                case .topLevel(let receiveID, let receiveIDType):
                    msgID = try await coordinator.messaging.sendImageMessage(
                        imageKey: imageKey,
                        receiveID: receiveID,
                        receiveIDType: receiveIDType,
                        replyToMessageID: nil,
                        inThread: false,
                        preferences: prefs
                    )
                case .reply(let replyMessageID, let inThread):
                    msgID = try await coordinator.messaging.sendImageMessage(
                        imageKey: imageKey,
                        receiveID: "",
                        receiveIDType: "",
                        replyToMessageID: replyMessageID,
                        inThread: inThread,
                        preferences: prefs
                    )
                }
                if !msgID.isEmpty { sentMessageIDs.append(msgID) }
                uploadedImages.append(["path": imageURL.path, "image_key": imageKey, "message_id": msgID])
            }

            // 3. Upload and send files.
            for fileURL in fileURLs {
                let fileKey = try await coordinator.messaging.uploadFile(
                    fileURL: fileURL,
                    fileType: nil,
                    preferences: prefs
                )
                let msgID: String
                switch resolution.mode {
                case .topLevel(let receiveID, let receiveIDType):
                    msgID = try await coordinator.messaging.sendFileMessage(
                        fileKey: fileKey,
                        receiveID: receiveID,
                        receiveIDType: receiveIDType,
                        replyToMessageID: nil,
                        inThread: false,
                        preferences: prefs
                    )
                case .reply(let replyMessageID, let inThread):
                    msgID = try await coordinator.messaging.sendFileMessage(
                        fileKey: fileKey,
                        receiveID: "",
                        receiveIDType: "",
                        replyToMessageID: replyMessageID,
                        inThread: inThread,
                        preferences: prefs
                    )
                }
                if !msgID.isEmpty { sentMessageIDs.append(msgID) }
                uploadedFiles.append(["path": fileURL.path, "file_key": fileKey, "message_id": msgID])
            }
            sendError = nil
        } catch {
            sendError = error
        }

        if let boundSplitPaneID, !sentMessageIDs.isEmpty {
            await coordinator.syncEngine.sealStreamAfterProactiveSend(
                paneID: boundSplitPaneID,
                sentMessageIDs: sentMessageIDs
            )
        }
        if let lockedPaneID {
            coordinator.topicStore.unlockPane(lockedPaneID)
        }
        if let sendError {
            throw sendError
        }

        var response: [String: Any] = [
            "message_ids": sentMessageIDs,
            "mode": useTextMode ? "text" : "card",
            "uploaded_images": uploadedImages,
            "uploaded_files": uploadedFiles,
        ]
        if let first = sentMessageIDs.first {
            response["message_id"] = first
        }
        switch resolution.mode {
        case .topLevel(let receiveID, let receiveIDType):
            response["delivery"] = "top_level"
            response["receive_id"] = receiveID
            response["receive_id_type"] = receiveIDType
        case .reply(let replyMessageID, let inThread):
            response["delivery"] = inThread ? "thread" : "reply"
            response["reply_to"] = replyMessageID
        }
        return response
    }

    // MARK: - Topic Root Title Update

    static func updateTopicTitlePayload(
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        let prefs = coordinator.preferences
        guard prefs.hasCredentials else {
            throw LocalControlFailure("Feishu bot credentials are not configured", code: .permissionDenied)
        }
        guard let paneID else {
            throw LocalControlFailure("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK", code: .badRequest)
        }
        let rawTitle = stringArg(args, "title") ?? ""
        let normalizedTitle = FeishuStreamingCardBuilder.truncatedTopicTitle(rawTitle)
        guard !normalizedTitle.isEmpty else {
            throw LocalControlFailure("Topic title cannot be empty", code: .badRequest)
        }
        // fugue-server streams the topic (`feishu_topic_title.v1`): it sets the title.
        if let forwarded = try await coordinator.forwardTopicTitleToServer(paneID: paneID, title: normalizedTitle) {
            return forwarded
        }

        do {
            let result = try await coordinator.updateTopicRootTitle(paneID: paneID, title: normalizedTitle)
            var response: [String: Any] = [
                "pane_id": paneID.uuidString,
                "block_id": result.binding.blockID,
                "root_message_id": result.binding.rootMessageID,
                "updated_message_ids": result.updatedRootMessageIDs,
                "title": result.binding.customTopicTitle ?? normalizedTitle
            ]
            if let chatID = result.binding.chatID(forRoot: result.binding.rootMessageID), !chatID.isEmpty {
                response["chat_id"] = chatID
            }
            return response
        } catch let err as FeishuBridgeSyncEngine.TopicTitleUpdateError {
            switch err {
            case .emptyTitle:
                throw LocalControlFailure(err.localizedDescription, code: .badRequest)
            case .notBound, .noRootMessage:
                throw LocalControlFailure(err.localizedDescription, code: .notFound)
            case .paneBusy:
                throw LocalControlFailure(err.localizedDescription, code: .internalError)
            }
        } catch let failure as LocalControlFailure {
            throw failure
        } catch {
            throw LocalControlFailure(error.localizedDescription, code: .internalError)
        }
    }

    // MARK: - Long Body Chunking

    /// Splits a long message body into UTF-8 byte-bounded sequential chunks, preferring paragraph
    /// (`\n\n`) and line (`\n`) boundaries and optionally keeping Markdown fenced code blocks balanced.
    nonisolated static func splitBodyForDelivery(
        _ text: String,
        maxChunkUTF8Bytes: Int,
        preserveCodeFences: Bool
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        let limit = max(16, maxChunkUTF8Bytes)
        guard text.utf8.count > limit else { return [text] }

        var chunks: [String] = []
        var remaining = text
        var activeFence: (marker: String, openingLine: String)? = nil
        let maxOpeningBytes = max(32, limit / 4)

        while !remaining.isEmpty {
            let reopenPrefix = preserveCodeFences ? (activeFence.map { "\($0.openingLine)\n" } ?? "") : ""
            if reopenPrefix.utf8.count + remaining.utf8.count <= limit {
                chunks.append(reopenPrefix + remaining)
                break
            }

            let closeReserve = preserveCodeFences ? 12 : 0
            let contentBudget = max(1, limit - reopenPrefix.utf8.count - closeReserve)

            var idx = remaining.startIndex
            var hardCut = remaining.startIndex
            var bytes = 0
            var lastNewline: String.Index? = nil
            var lastParagraphBreak: String.Index? = nil

            while idx < remaining.endIndex {
                let next = remaining.index(after: idx)
                let chBytes = remaining[idx..<next].utf8.count
                if bytes + chBytes > contentBudget {
                    if hardCut == remaining.startIndex {
                        hardCut = next
                    }
                    break
                }
                if remaining[idx] == "\n" {
                    if bytes >= contentBudget / 3 {
                        lastNewline = idx
                    }
                    if next < remaining.endIndex, remaining[next] == "\n", bytes >= contentBudget / 2 {
                        lastParagraphBreak = idx
                    }
                }
                bytes += chBytes
                hardCut = next
                idx = next
            }

            let cut: String.Index
            let advanceStart: String.Index
            if let para = lastParagraphBreak, para > remaining.startIndex {
                cut = para
                let afterFirst = remaining.index(after: para)
                advanceStart = remaining.index(after: afterFirst)
            } else if let nl = lastNewline, nl > remaining.startIndex {
                cut = nl
                advanceStart = remaining.index(after: nl)
            } else {
                cut = hardCut
                advanceStart = hardCut
            }

            let slice = String(remaining[..<cut])
            remaining = String(remaining[advanceStart...])

            if preserveCodeFences {
                for line in slice.components(separatedBy: "\n") {
                    updateCodeFenceState(&activeFence, forLine: line, maxOpeningLineBytes: maxOpeningBytes)
                }
                var chunkText = reopenPrefix + slice
                if let fence = activeFence, !remaining.isEmpty {
                    chunkText += "\n\(fence.marker)"
                }
                chunks.append(chunkText)
            } else {
                chunks.append(slice)
            }
        }

        return chunks
    }

    private nonisolated static func updateCodeFenceState(
        _ activeFence: inout (marker: String, openingLine: String)?,
        forLine rawLine: String,
        maxOpeningLineBytes: Int
    ) {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "`" || first == "~" else { return }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return }
        let marker = String(repeating: String(first), count: count)
        let rest = String(trimmed.dropFirst(count))
        if let current = activeFence {
            if current.marker.first == first,
               count >= current.marker.count,
               rest.trimmingCharacters(in: .whitespaces).isEmpty {
                activeFence = nil
            }
        } else {
            if first == "`" && rest.contains("`") { return }
            let safeOpening = trimmed.utf8.count <= maxOpeningLineBytes ? trimmed : marker
            activeFence = (marker: marker, openingLine: safeOpening)
        }
    }

    /// Builds one or more Card 2.0 payloads for proactive sending, guaranteeing every card's
    /// encoded JSON stays within `maxEncodedCardBytes` (default 29,500 B, below Feishu's 30 KB limit).
    static func buildProactiveCardChunks(
        title: String?,
        markdown: String,
        mentionOpenIDs: [String] = [],
        maxMarkdownBytes: Int = maxCardMarkdownChunkBytes,
        maxEncodedCardBytes: Int = FeishuStreamingCardBuilder.maxEncodedCardBytes
    ) throws -> [Data] {
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [try FeishuStreamingCardBuilder.buildProactiveCardData(
                title: cleanTitle.isEmpty ? nil : cleanTitle,
                markdown: "",
                mentionOpenIDs: mentionOpenIDs
            )]
        }

        var budget = max(512, maxMarkdownBytes)
        var latestCards: [Data] = []
        for _ in 0..<8 {
            let rawChunks = splitBodyForDelivery(
                markdown,
                maxChunkUTF8Bytes: budget,
                preserveCodeFences: true
            )
            let total = rawChunks.count
            var built: [Data] = []
            built.reserveCapacity(total)
            for (idx, chunk) in rawChunks.enumerated() {
                let chunkTitle: String?
                if cleanTitle.isEmpty {
                    chunkTitle = nil
                } else if total > 1 {
                    chunkTitle = "\(cleanTitle) (\(idx + 1)/\(total))"
                } else {
                    chunkTitle = cleanTitle
                }
                let cardData = try FeishuStreamingCardBuilder.buildProactiveCardData(
                    title: chunkTitle,
                    markdown: chunk,
                    mentionOpenIDs: idx == 0 ? mentionOpenIDs : []
                )
                built.append(cardData)
            }
            latestCards = built
            let maxActual = built.map(\.count).max() ?? 0
            if maxActual <= maxEncodedCardBytes || budget <= 512 {
                return built
            }
            let scaled = (budget * maxEncodedCardBytes) / max(maxActual + 1024, maxEncodedCardBytes + 1)
            budget = max(512, min(budget / 2, scaled))
        }
        return latestCards
    }

    // MARK: - Helpers

    private nonisolated static func partialChunkFailure(
        failedIndex: Int,
        totalChunks: Int,
        sentMessageIDs: [String],
        underlyingError: Error
    ) -> LocalControlFailure {
        let sentChunks = failedIndex
        let failedChunk = failedIndex + 1
        let idsText = sentMessageIDs.isEmpty ? "none" : sentMessageIDs.joined(separator: ", ")
        let warning = "Do not retry the entire message to avoid duplicate deliveries."
        let message = "Failed on chunk \(failedChunk)/\(totalChunks) (already sent \(sentChunks)/\(totalChunks) chunks; sent message_ids: [\(idsText)]). \(warning) Cause: \(underlyingError.localizedDescription)"
        let details: [String: ConfigurationValue] = [
            "partial_send": .bool(true),
            "sent_chunks": .number(Double(sentChunks)),
            "total_chunks": .number(Double(totalChunks)),
            "failed_chunk": .number(Double(failedChunk)),
            "sent_message_ids": .array(sentMessageIDs.map(ConfigurationValue.string)),
            "message_ids": .array(sentMessageIDs.map(ConfigurationValue.string)),
            "retry_warning": .string(warning),
        ]
        return LocalControlFailure(message, code: .internalError, details: details)
    }

    private static func validateLocalFiles(_ paths: [String], label: String) throws -> [URL] {
        let fm = FileManager.default
        return try paths.map { raw in
            let expanded = (raw as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue else {
                throw LocalControlFailure("Cannot find \(label) file: \(raw)", code: .badRequest)
            }
            return URL(fileURLWithPath: expanded)
        }
    }

    private static func stringArg(_ args: [String: ConfigurationValue], _ key: String) -> String? {
        if case .string(let value) = args[key] { return value }
        return nil
    }

    private static func boolArg(_ args: [String: ConfigurationValue], _ key: String) -> Bool {
        if case .bool(let value) = args[key] { return value }
        return false
    }

    private static func stringArrayArg(_ args: [String: ConfigurationValue], _ key: String) -> [String] {
        guard case .array(let items) = args[key] else { return [] }
        return items.compactMap { item in
            if case .string(let s) = item { return s }
            return nil
        }
    }

    private static func connectionStateName(_ state: FeishuConnectionState) -> String {
        switch state {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reconnecting(let reason): return "reconnecting: \(reason)"
        case .failed(let reason): return "failed: \(reason)"
        }
    }
}
