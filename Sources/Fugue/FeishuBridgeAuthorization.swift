import Foundation

/// Dispatches inbound Feishu WebSocket messages and card action callbacks across `FeishuBridgeAuthPolicy`,
/// `FeishuTopicStore`, `FeishuBridgeSyncEngine`, `FeishuBridgeSlashHandlers`, and `FeishuBridgeTopicSharing`.
@MainActor
final class FeishuBridgeInboundRouter {
    struct Environment {
        let preferences: () -> FeishuBridgePreferences
        let updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
        let botDisplayName: () -> String?
        let botOpenID: () -> String?
        let setStatusBanner: ((message: String, isError: Bool)?) -> Void
        let sendWelcomeCard: () -> Void
        let scheduleEngine: () -> FeishuScheduleEngine?
        /// How to ask the Mac's user before an inbound event makes its sender the owner; `nil` denies.
        var confirmOwnerPairing: () -> FeishuOwnerPairingConfirmation? = { nil }
        /// Returns true when `chatID` is reserved as a dedicated scheduled-task group.
        var isScheduleDedicatedGroup: (String) -> Bool = { _ in false }
        /// True when `fugue-server` owns flat group bindings (`feishu_groups.v1`).
        var serverManagesGroups: () -> Bool = { false }
        /// Authoritative flat group binding for `chatID` (the server's when `serverManagesGroups`
        /// is true, else `topicStore`'s). Nil falls back to `topicStore`.
        var groupBindingForChat: ((String) -> FeishuGroupBinding?)? = nil
    }

    private struct CachedInboundImages {
        let chatID: String
        let paths: [String]
        let savedAt: Date
    }

    private struct CachedInboundAttachments {
        let chatID: String
        let attachments: [FeishuDownloadedAttachment]
        let savedAt: Date
    }

    private struct InboundImageResolution {
        var directPaths: [String] = []
        var quotedPaths: [String] = []
        var directAttachments: [FeishuDownloadedAttachment] = []
        var quotedAttachments: [FeishuDownloadedAttachment] = []
        var attemptedDownloadCount: Int = 0
        var attemptedAttachmentCount: Int = 0
        var firstError: Error? = nil

        var allPaths: [String] {
            var seen = Set<String>()
            var result: [String] = []
            for path in quotedPaths + directPaths where seen.insert(path).inserted {
                result.append(path)
            }
            return result
        }

        var allAttachments: [FeishuDownloadedAttachment] {
            var seen = Set<String>()
            var result: [FeishuDownloadedAttachment] = []
            for item in quotedAttachments + directAttachments where seen.insert(item.url.path).inserted {
                result.append(item)
            }
            return result
        }

        var totalAttempted: Int { attemptedDownloadCount + attemptedAttachmentCount }
    }

    private static let cachedImageTTL: TimeInterval = FeishuInboundImageDownloader.defaultMaxAge
    private static let maxCachedImageEntries = 128

    let topicStore: FeishuTopicStore
    let authPolicy: FeishuBridgeAuthPolicy
    let syncEngine: FeishuBridgeSyncEngine
    let slashHandlers: FeishuBridgeSlashHandlers
    let topicSharing: FeishuBridgeTopicSharing
    let messaging: FeishuBridgeMessaging
    var userOAuthHandler: FeishuUserOAuthCommandHandler?
    var askCoordinator: FeishuBridgeAskCoordinator?
    private struct MentionRequiredNoticeKey: Equatable {
        let paneID: UUID
        let boundAt: Date
        let otherBots: [String]
    }

    private let env: Environment
    private var mentionFreeNoticeSentAt: [String: Date] = [:]
    private var mentionRequiredNotified: [String: MentionRequiredNoticeKey] = [:]
    private var recentInboundImages: [String: CachedInboundImages] = [:]
    private var recentInboundAttachments: [String: CachedInboundAttachments] = [:]

    init(
        topicStore: FeishuTopicStore,
        authPolicy: FeishuBridgeAuthPolicy,
        syncEngine: FeishuBridgeSyncEngine,
        slashHandlers: FeishuBridgeSlashHandlers,
        topicSharing: FeishuBridgeTopicSharing,
        messaging: FeishuBridgeMessaging,
        environment: Environment
    ) {
        self.topicStore = topicStore
        self.authPolicy = authPolicy
        self.syncEngine = syncEngine
        self.slashHandlers = slashHandlers
        self.topicSharing = topicSharing
        self.messaging = messaging
        self.env = environment
    }

    func resetCaches() {
        recentInboundImages.removeAll()
        recentInboundAttachments.removeAll()
        mentionRequiredNotified.removeAll()
    }

    @discardableResult
    func handleInboundEvent(_ event: FeishuInboundEvent) async -> [String: Any]? {
        let initialPrefs = env.preferences()
        if !initialPrefs.allowInboundControl {
            if case .cardAction(let action) = event,
               (action.value["op"] ?? "") == "open_web_terminal" {
                guard authPolicy.recordEventIDIfNew(action.eventID) else { return nil }
                return await slashHandlers.handleOpenWebTerminal(action)
            }
            if case .cardAction = event {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Inbound prompt control is disabled in Fugue settings.")
                )
            }
            return nil
        }

        if initialPrefs.trimmedTargetID.isEmpty {
            guard authPolicy.recordEventIDIfNew(event.eventID) else { return nil }
            if let statusMessage = await authPolicy.applyAutoPairIfNeeded(
                event,
                preferences: initialPrefs,
                updatePreferences: env.updatePreferences,
                confirmOwner: env.confirmOwnerPairing()
            ) {
                env.setStatusBanner((statusMessage, false))
            }
            let pairedPrefs = env.preferences()
            if !pairedPrefs.trimmedTargetID.isEmpty {
                env.sendWelcomeCard()
                if pairedPrefs.autoBindAgentPanes {
                    Task { await self.syncEngine.tickStreamingLoop() }
                }
                if case .message = event {
                    return nil
                }
            }
        }

        let prefs = env.preferences()
        switch event {
        case .cardAction(let action):
            let op = action.value["op"] ?? ""
            if op == "open_web_terminal" {
                guard authPolicy.recordEventIDIfNew(action.eventID) else { return nil }
                return await slashHandlers.handleOpenWebTerminal(action)
            }
            guard authPolicy.isOwnerCardAction(action, preferences: prefs) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Only the paired Fugue owner can control this session.")
                )
            }
            guard authPolicy.recordEventIDIfNew(action.eventID) else { return nil }
            return await handleInboundCardAction(action)

        case .message(let msg):
            // Kept in the system log (IDs only), so a message that got no answer can be traced.
            FeishuBridgeLogger.auth.notice("Feishu message \(msg.messageID, privacy: .public) in \(msg.chatType, privacy: .public) chat \(msg.chatID, privacy: .public)")
            if authPolicy.isOwnerMessage(msg, preferences: prefs) {
                guard authPolicy.recordEventIDIfNew(msg.eventID) else { return nil }
                await handleOwnerInboundMessage(msg)
                return nil
            }
            let guestText = authPolicy.sanitizeInboundMessageText(msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName())
            if FeishuSlashCommand.parsePrimaryBotCommand(guestText) != nil {
                // Only the owner chooses the primary bot, and `/primary` is never a prompt.
                if msg.chatType != "p2p",
                   authPolicy.isBotMentioned(in: msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName()),
                   authPolicy.recordEventIDIfNew(msg.eventID),
                   authPolicy.shouldNotifyUnauthorizedUser(rootMessageID: "primary:" + msg.chatID, senderOpenID: msg.senderOpenID) {
                    await replyPrimaryBotNotice(to: msg, body: L("Only the owner of this bot can choose the group's primary bot."))
                }
                return nil
            }
            if await handleFlatGroupGuestMessage(msg, preferences: prefs) {
                return nil
            }
            if let binding = topicStore.findBinding(forMessage: msg) {
                if let grant = authPolicy.matchingCollaboratorGrant(
                    openID: msg.senderOpenID,
                    chatID: msg.chatID,
                    binding: binding,
                    preferences: prefs,
                    updatePreferences: env.updatePreferences
                ) {
                    guard await isForThisBot(msg) else { return nil }
                    guard authPolicy.recordEventIDIfNew(msg.eventID) else { return nil }
                    await handleCollaboratorInboundMessage(msg, binding: binding, grant: grant)
                    return nil
                }
                if authPolicy.isBotMentioned(in: msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName()),
                   !msg.senderOpenID.isEmpty {
                    guard authPolicy.recordEventIDIfNew(msg.eventID) else { return nil }
                    let targetRoot = msg.rootID.flatMap { $0.isEmpty ? nil : $0 } ?? binding.rootMessageID
                    if authPolicy.shouldNotifyUnauthorizedUser(rootMessageID: targetRoot, senderOpenID: msg.senderOpenID) {
                        let botPrefix = env.botDisplayName().flatMap { $0.isEmpty ? nil : "@\($0) " } ?? ""
                        do {
                            let statusData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                                title: "🔒 \(L("Read-Only Shared Thread"))",
                                tagText: "L0",
                                tagColor: "neutral",
                                bodyMarkdown: L(format: "Only the session owner or granted collaborators can send prompts here. Ask the owner to reply `%@/grant @you` in this thread.", botPrefix),
                                mentionOpenID: authPolicy.resolvedMentionOpenID(
                                    preferred: msg.senderOpenID,
                                    fallbackToOwner: false,
                                    preferences: prefs,
                                    botOpenID: env.botOpenID()
                                )
                            )
                            await syncEngine.replyNoticeCard(
                                to: msg,
                                binding: binding,
                                fallbackRootMessageID: binding.rootMessageID,
                                cardData: statusData
                            )
                        } catch {
                            FeishuBridgeLogger.sync.warning("Failed to build read-only thread notice card: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                    return nil
                }
            }
            return nil
        }
    }

    func handleInboundCardAction(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let op = action.value["op"] ?? ""
        switch op {
        case "open_web_terminal":
            return await slashHandlers.handleOpenWebTerminal(action)
        case "open_relay_launcher":
            return await slashHandlers.handleOpenRelayLauncher(action)
        case "open_share_picker":
            return await topicSharing.handleOpenSharePicker(action)
        case "share_topic_submit":
            return await topicSharing.handleShareTopicSubmit(action)
        case "share_topic_cancel":
            return await topicSharing.handleShareTopicCancel(action)
        case "launcher_select_session":
            return await topicSharing.handleLauncherSessionChange(action)
        case "launcher_select_agent":
            return await topicSharing.handleLauncherAgentChange(action)
        case "launcher_select_model":
            return await topicSharing.handleLauncherModelChange(action)
        case "launcher_cancel":
            return await topicSharing.handleLauncherCancel(action)
        case "launcher_submit":
            return await topicSharing.handleLauncherSubmit(action)
        case "group_bind_submit":
            return await topicSharing.handleGroupBindSubmit(action)
        case "group_bind_cancel":
            return await topicSharing.handleGroupBindCancel(action)
        case "cursor_question_pick", "cursor_question_submit":
            return await topicSharing.handleCursorQuestionAction(action)
        case "ask_quick", "ask_submit", "ask_passthrough":
            return await askCoordinator?.handleCardAction(action)
        default:
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "info",
                toastContent: L("Please reply directly in this topic thread to send prompts.")
            )
        }
    }

    func handleOwnerInboundMessage(_ msg: FeishuInboundMessage) async {
        if msg.chatType == "p2p",
           env.preferences().trimmedOwnerOpenID.isEmpty,
           !msg.senderOpenID.isEmpty {
            env.updatePreferences { $0.ownerOpenID = msg.senderOpenID }
        }
        let botOpenID = env.botOpenID()
        let botDisplayName = env.botDisplayName()
        let trimmed = authPolicy.sanitizeInboundMessageText(msg, botOpenID: botOpenID, botDisplayName: botDisplayName)
        let isThreadReply = !(msg.rootID ?? "").isEmpty || !(msg.parentID ?? "").isEmpty

        if let command = FeishuSlashCommand.parsePrimaryBotCommand(trimmed) {
            if msg.chatType == "p2p" {
                await replyPrimaryBotNotice(to: msg, body: L("Send /primary in a group chat: it chooses whether this bot takes messages there without an @mention."))
            } else if await isForThisBot(msg) {
                // Another bot's `/primary` is left to that bot.
                await handlePrimaryBotCommand(command, msg: msg)
            }
            return
        }

        if let scheduleArgs = FeishuSlashCommand.parseScheduleArgs(from: trimmed),
           let engine = env.scheduleEngine() {
            let addressed: Bool
            if msg.chatType == "p2p" {
                addressed = true
            } else {
                addressed = await isForThisBot(msg)
            }
            if addressed {
                let binding = topicStore.findBinding(forMessage: msg)
                await slashHandlers.handleScheduleCommand(scheduleArgs, msg: msg, binding: binding, engine: engine)
                return
            }
        }

        if let authArgs = FeishuSlashCommand.parseAuthCommandArgs(from: trimmed), let userOAuthHandler {
            if await isForThisBot(msg) {
                let binding = topicStore.findBinding(forMessage: msg)
                await userOAuthHandler.handleAuthCommand(args: authArgs, msg: msg, binding: binding)
            }
            return
        }

        if FeishuUserOAuthService.isCallbackURL(trimmed), let userOAuthHandler {
            if await isForThisBot(msg) {
                let binding = topicStore.findBinding(forMessage: msg)
                await userOAuthHandler.handleCallbackURLPaste(trimmed, msg: msg, binding: binding)
            }
            return
        }

        if await handleFlatGroupOwnerMessage(msg, trimmed: trimmed) {
            return
        }

        if isThreadReply {
            if let binding = topicStore.findBinding(forMessage: msg) {
                let parentID = (msg.parentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let mayHaveQuotedImages = !parentID.isEmpty
                    && parentID != msg.messageID
                    && !binding.matchesMessageID(parentID)
                guard !trimmed.isEmpty || !msg.imageKeys.isEmpty || !msg.fileAttachments.isEmpty || mayHaveQuotedImages else { return }
                guard await isForThisBot(msg) else { return }

                if !trimmed.isEmpty && FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed) {
                    await slashHandlers.handleCollaboratorCommand(trimmed, msg: msg, binding: binding)
                    return
                }

                if askCoordinator?.tryConsumeTextReply(msg, trimmed: trimmed, boundPaneID: binding.paneID) == true {
                    return
                }

                await deliverOwnerMessage(msg, trimmed: trimmed, binding: binding, rootMessageID: msg.rootID)
                return
            }

            if let rootID = msg.rootID, !rootID.isEmpty, topicStore.isExitedRootMessageID(rootID) {
                guard (!trimmed.isEmpty || !msg.imageKeys.isEmpty || !msg.fileAttachments.isEmpty),
                      (msg.chatType == "p2p" || authPolicy.isBotMentioned(in: msg, botOpenID: botOpenID, botDisplayName: botDisplayName)) else {
                    return
                }
                do {
                    let exitedCard = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                        title: "⏹ \(L("Session Exited"))",
                        tagText: L("Exited"),
                        tagColor: "neutral",
                        bodyMarkdown: L("This agent terminal session has exited and can no longer receive input. Send a message in the main chat to start a new session."),
                        mentionOpenID: authPolicy.resolvedMentionOpenID(
                            preferred: msg.senderOpenID,
                            preferences: env.preferences(),
                            botOpenID: botOpenID
                        )
                    )
                    await syncEngine.replyNoticeCard(to: msg, binding: nil, fallbackRootMessageID: rootID, cardData: exitedCard)
                } catch {
                    FeishuBridgeLogger.sync.warning("Failed to build archived-exit reply card: \(error.localizedDescription, privacy: .public)")
                }
                return
            }

            // Reply/Quote to an UNBOUND message
            if msg.chatType == "p2p" || authPolicy.isBotMentioned(in: msg, botOpenID: botOpenID, botDisplayName: botDisplayName) {
                if !trimmed.isEmpty && FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed) {
                    await slashHandlers.handleCollaboratorCommand(trimmed, msg: msg, binding: nil)
                    return
                }
                if !trimmed.isEmpty && FeishuBridgeSlashHandlers.parseSlashEscFollowUp(from: trimmed) != nil {
                    await slashHandlers.postStatusReply(
                        title: "⎋ \(L("Interrupt Session"))",
                        tagText: L("No Session"),
                        tagColor: "neutral",
                        bodyMarkdown: L("Send /esc (or /esc <new instruction>) inside an active session thread or bound group to interrupt the running agent."),
                        msg: msg,
                        binding: nil
                    )
                    return
                }
                await handleUnboundQuotedOrForwardedMessage(msg)
            }
            return
        }

        // Top-level Direct Forward (`merge_forward` or `interactive` card)
        if msg.msgType == "merge_forward" || msg.msgType == "interactive" {
            if msg.chatType == "p2p" || authPolicy.isBotMentioned(in: msg, botOpenID: botOpenID, botDisplayName: botDisplayName) {
                if msg.chatType != "p2p" && env.isScheduleDedicatedGroup(msg.chatID) {
                    await topicSharing.replyDedicatedScheduleGroupNotice(to: msg)
                    return
                }
                await handleUnboundQuotedOrForwardedMessage(msg)
            }
            return
        }

        guard authPolicy.shouldTriggerSessionLauncher(for: msg, botOpenID: botOpenID, botDisplayName: botDisplayName) else { return }

        if !trimmed.isEmpty && FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed) {
            await slashHandlers.handleCollaboratorCommand(trimmed, msg: msg, binding: nil)
            return
        }

        if !trimmed.isEmpty && FeishuBridgeSlashHandlers.parseSlashEscFollowUp(from: trimmed) != nil {
            await slashHandlers.postStatusReply(
                title: "⎋ \(L("Interrupt Session"))",
                tagText: L("No Session"),
                tagColor: "neutral",
                bodyMarkdown: L("Send /esc (or /esc <new instruction>) inside an active session thread or bound group to interrupt the running agent."),
                msg: msg,
                binding: nil
            )
            return
        }

        if msg.chatType != "p2p" && env.isScheduleDedicatedGroup(msg.chatID) {
            await topicSharing.replyDedicatedScheduleGroupNotice(to: msg)
            return
        }

        if !trimmed.isEmpty,
           let shareQuery = FeishuBridgeSlashHandlers.parseSlashShareQuery(from: trimmed),
           let (sourceSession, sourcePane) = slashHandlers.preferredSourceAgentPaneForRelay() {
            await topicSharing.handleSlashShareInTopic(
                query: shareQuery,
                binding: topicStore.binding(for: sourcePane.id),
                pane: sourcePane,
                in: sourceSession,
                msg: msg
            )
            return
        }

        if !msg.imageReferences.isEmpty || !msg.fileAttachments.isEmpty {
            let prefs = env.preferences()
            var imagePaths: [String] = []
            var downloadedAttachments: [FeishuDownloadedAttachment] = []
            var firstError: Error?
            var attemptedImages = 0
            var attemptedFiles = 0

            if !msg.imageReferences.isEmpty {
                let download = await downloadImageReferences(msg.imageReferences, preferences: prefs)
                imagePaths = download.paths
                attemptedImages = download.attempted
                if firstError == nil { firstError = download.firstError }
                if !download.paths.isEmpty {
                    cacheImagePaths(download.paths, forMessageID: msg.messageID, chatID: msg.chatID)
                }
            }
            if !msg.fileAttachments.isEmpty {
                let download = await downloadFileReferences(msg.fileAttachments, preferences: prefs)
                downloadedAttachments = download.attachments
                attemptedFiles = download.attempted
                if firstError == nil { firstError = download.firstError }
                if !download.attachments.isEmpty {
                    cacheAttachments(download.attachments, forMessageID: msg.messageID, chatID: msg.chatID)
                }
            }

            if imagePaths.isEmpty && downloadedAttachments.isEmpty && (attemptedImages + attemptedFiles) > 0 {
                await postMediaDownloadErrorCard(
                    error: firstError,
                    isAttachmentOnly: attemptedImages == 0,
                    msg: msg,
                    binding: nil,
                    fallbackToOwnerMention: true
                )
                return
            }
            let basePrompt = FeishuBridgeSlashHandlers.parseSlashRelayInstruction(from: trimmed)
                ?? FeishuBridgeSlashHandlers.extractLauncherPrompt(from: msg.text)
            let effectivePrompt = Self.composePrompt(
                text: basePrompt,
                imagePaths: imagePaths,
                attachments: downloadedAttachments
            )
            await slashHandlers.presentSessionLauncher(for: msg, initialPromptOverride: effectivePrompt)
            return
        }

        await slashHandlers.presentSessionLauncher(for: msg)
    }

    /// Sends an owner's message to the session behind `binding`: slash commands that act on the
    /// session, otherwise a prompt typed into its terminal. `rootMessageID` is the session root the
    /// message belongs to (its thread root, or the flat root it continues), if known.
    private func deliverOwnerMessage(
        _ msg: FeishuInboundMessage,
        trimmed: String,
        binding: FeishuTopicBinding,
        rootMessageID: String?
    ) async {
        let botOpenID = env.botOpenID()
        guard let (model, pane) = syncEngine.locatePane(binding.paneID),
              !pane.isClosed,
              pane.exited == nil,
              !FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding) else {
            await syncEngine.finalizeExitedTopic(
                paneID: binding.paneID,
                livePane: syncEngine.locatePane(binding.paneID)?.1,
                lockTimeout: topicStore.inboundPaneLockTimeout,
                reason: "a message found the agent exited"
            )
            do {
                let exitedCard = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                    title: "⏹ \(L("Session Exited"))",
                    tagText: L("Exited"),
                    tagColor: "neutral",
                    bodyMarkdown: L("This agent terminal session has exited and can no longer receive input. Send a message in the main chat to start a new session."),
                    mentionOpenID: authPolicy.resolvedMentionOpenID(
                        preferred: msg.senderOpenID,
                        preferences: env.preferences(),
                        botOpenID: botOpenID
                    )
                )
                await syncEngine.replyNoticeCard(
                    to: msg,
                    binding: binding,
                    fallbackRootMessageID: binding.rootMessageID,
                    cardData: exitedCard
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to build session-exited reply card: \(error.localizedDescription, privacy: .public)")
            }
            return
        }

        if !trimmed.isEmpty && FeishuBridgeSlashHandlers.isSlashWebTerminalCommand(trimmed) {
            await slashHandlers.deliverWebTerminalLinkForBoundTopic(
                binding: binding,
                pane: pane,
                in: model,
                msg: msg,
                writableOverride: nil
            )
            return
        }

        if !trimmed.isEmpty, let shareQuery = FeishuBridgeSlashHandlers.parseSlashShareQuery(from: trimmed) {
            await topicSharing.handleSlashShareInTopic(
                query: shareQuery,
                binding: binding,
                pane: pane,
                in: model,
                msg: msg
            )
            return
        }

        if !trimmed.isEmpty, let escFollowUp = FeishuBridgeSlashHandlers.parseSlashEscFollowUp(from: trimmed) {
            let effectiveFollowUp: String
            if escFollowUp.isEmpty && msg.imageReferences.isEmpty && msg.fileAttachments.isEmpty {
                // Bare `/esc` interrupts immediately without pulling in images from a quoted parent message.
                effectiveFollowUp = ""
            } else {
                let resolvedImages = await resolveImagesForBoundMessage(msg, binding: binding)
                if resolvedImages.allPaths.isEmpty && resolvedImages.allAttachments.isEmpty && resolvedImages.totalAttempted > 0 {
                    await postMediaDownloadErrorCard(
                        error: resolvedImages.firstError,
                        isAttachmentOnly: resolvedImages.attemptedDownloadCount == 0,
                        msg: msg,
                        binding: binding,
                        fallbackToOwnerMention: true
                    )
                    return
                }
                effectiveFollowUp = Self.composePrompt(
                    text: escFollowUp,
                    imagePaths: resolvedImages.allPaths,
                    attachments: resolvedImages.allAttachments
                )
            }
            let delivered = await topicSharing.deliverInterruptToBoundTopic(
                followUpPrompt: effectiveFollowUp.isEmpty ? nil : effectiveFollowUp,
                binding: binding,
                pane: pane,
                in: model,
                senderOpenID: msg.senderOpenID,
                replyRootMessageID: rootMessageID,
                replyChatID: msg.chatID,
                replyChatType: msg.chatType,
                sourceMessageID: msg.messageID
            )
            if !delivered {
                await postPaneBusyNotice(to: msg, binding: binding)
            }
            return
        }

        let resolvedImages = await resolveImagesForBoundMessage(msg, binding: binding)
        if resolvedImages.allPaths.isEmpty && resolvedImages.allAttachments.isEmpty && resolvedImages.totalAttempted > 0 {
            await postMediaDownloadErrorCard(
                error: resolvedImages.firstError,
                isAttachmentOnly: resolvedImages.attemptedDownloadCount == 0,
                msg: msg,
                binding: binding,
                fallbackToOwnerMention: true
            )
            return
        }

        if !trimmed.isEmpty, let relayNote = FeishuBridgeSlashHandlers.parseSlashRelayInstruction(from: trimmed) {
            let targetChatID = !msg.chatID.isEmpty ? msg.chatID : (binding.chatID ?? "")
            let effectiveRelayPrompt = Self.composePrompt(
                text: relayNote,
                imagePaths: resolvedImages.allPaths,
                attachments: resolvedImages.allAttachments
            )
            _ = await slashHandlers.presentRelayLauncher(
                sourcePane: pane,
                in: model,
                chatID: targetChatID,
                chatType: msg.chatType.isEmpty ? (binding.chatType ?? "") : msg.chatType,
                creatorOpenID: msg.senderOpenID,
                initialPrompt: effectiveRelayPrompt
            )
            return
        }

        let effectivePrompt = Self.composePrompt(
            text: trimmed,
            imagePaths: resolvedImages.allPaths,
            attachments: resolvedImages.allAttachments
        )
        guard !effectivePrompt.isEmpty else { return }

        let delivered = await topicSharing.deliverPromptToBoundTopic(
            prompt: effectivePrompt,
            binding: binding,
            pane: pane,
            in: model,
            senderOpenID: msg.senderOpenID,
            replyRootMessageID: rootMessageID,
            replyChatID: msg.chatID,
            replyChatType: msg.chatType,
            sourceMessageID: msg.messageID
        )
        if !delivered {
            await postPaneBusyNotice(to: msg, binding: binding)
        }
    }

    /// The message waited `inboundPaneLockTimeout` for its terminal tab, which another operation
    /// held, and was not typed into it. Without this notice the message would just go unanswered.
    private func postPaneBusyNotice(to msg: FeishuInboundMessage, binding: FeishuTopicBinding?) async {
        guard let card = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: "⚠️ \(L("Message Not Delivered"))",
            tagText: L("Busy"),
            tagColor: "neutral",
            bodyMarkdown: Self.paneBusyNoticeBody,
            mentionOpenID: authPolicy.resolvedMentionOpenID(
                preferred: msg.senderOpenID,
                fallbackToOwner: false,
                preferences: env.preferences(),
                botOpenID: env.botOpenID()
            )
        ) else { return }
        await syncEngine.replyNoticeCard(
            to: msg,
            binding: binding,
            fallbackRootMessageID: binding?.rootMessageID ?? "",
            cardData: card
        )
    }

    static var paneBusyNoticeBody: String {
        L("The terminal tab is still busy with an earlier update, so this message was not typed into it. Send it again in a moment.")
    }

    // MARK: - Group Mentions

    /// Whether `msg` is for this bot: every direct message, every message that @mentions it, and
    /// in groups the messages the mention-free rules give it.
    private func isForThisBot(_ msg: FeishuInboundMessage) async -> Bool {
        if msg.chatType == "p2p" { return true }
        if authPolicy.isBotMentioned(in: msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName()) { return true }
        return await takesUnmentionedGroupMessage(msg)
    }

    private func takesUnmentionedGroupMessage(_ msg: FeishuInboundMessage) async -> Bool {
        let prefs = env.preferences()
        guard prefs.groupMentionFree, !msg.chatID.isEmpty else { return false }
        let otherBots = await syncEngine.groupBotRoster.otherBots(inChat: msg.chatID)
        return FeishuGroupMentionRules.takesUnmentionedMessage(
            mentionFree: true,
            mentions: msg.mentions,
            otherBots: otherBots,
            primaryOverride: topicStore.primaryBotOverride(forChat: msg.chatID)
        )
    }

    /// `/primary`, `/primary off` and `/primary auto` in a group: whether this bot takes messages
    /// without an @mention while the group has other bots.
    private func handlePrimaryBotCommand(_ command: FeishuSlashCommand.PrimaryBotCommand, msg: FeishuInboundMessage) async {
        let botName = env.botDisplayName().flatMap { $0.isEmpty ? nil : $0 } ?? "Fugue"
        let prefs = env.preferences()
        var body: String
        switch command {
        case .makePrimary:
            topicStore.setPrimaryBotOverride(true, forChat: msg.chatID)
            body = L(format: "%@ is now this group's primary bot: even with other bots here, messages from you and granted members reach the agent without an @mention.", botName)
        case .yield:
            topicStore.setPrimaryBotOverride(false, forChat: msg.chatID)
            body = L(format: "While this group has other bots, %@ only takes messages that @mention it.", botName)
        case .followGlobal:
            topicStore.setPrimaryBotOverride(nil, forChat: msg.chatID)
            // The global rule is fixed (`FeishuFixedBehavior.actsAsPrimaryWithoutAGroupChoice`).
            body = L(format: "This group follows the global setting again: %@ only takes messages that @mention it when other bots are here.", botName)
        case .usage:
            body = L("Send /primary to make this bot the group's primary bot, /primary off to have it wait for an @mention, or /primary auto to follow the global setting.")
        }
        if command != .usage, !prefs.groupMentionFree {
            body += "\n\n" + L("Mention-free messages are turned off in Fugue settings, so the bot still needs an @mention.")
        }
        await replyPrimaryBotNotice(to: msg, body: body)
        if command != .usage {
            // Group cards tell members whether they need to @mention the bot.
            await syncEngine.refreshBoundTopicCardsForControlToggle()
        }
    }

    private func replyPrimaryBotNotice(to msg: FeishuInboundMessage, body: String) async {
        guard let card = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: "⭐ \(L("Primary Bot"))",
            tagText: L("Group"),
            tagColor: "blue",
            bodyMarkdown: body,
            mentionOpenID: authPolicy.resolvedMentionOpenID(
                preferred: msg.senderOpenID,
                fallbackToOwner: false,
                preferences: env.preferences(),
                botOpenID: env.botOpenID()
            )
        ) else { return }
        await syncEngine.replyCardInPlace(to: msg, cardData: card)
    }

    // MARK: - Flat Groups

    private func authoritativeGroupBinding(forChat chatID: String) -> FeishuGroupBinding? {
        if let lookup = env.groupBindingForChat {
            return lookup(chatID)
        }
        return topicStore.groupBinding(forChat: chatID)
    }

    /// A flat group's message and its group binding, if any. `explicit` is true when the message
    /// @mentions the bot or replies to a card of the group's tab; other messages may still be for the
    /// bot under the mention-free rules. Thread replies inside a topic-layout session are not flat.
    private func flatGroupTarget(for msg: FeishuInboundMessage) -> (group: FeishuGroupBinding?, mentioned: Bool, repliedToTab: Bool)? {
        guard env.preferences().isGroupFlatChatEnabled, msg.chatType != "p2p", !msg.chatID.isEmpty else { return nil }
        let group = authoritativeGroupBinding(forChat: msg.chatID)
        let mentioned = authPolicy.isBotMentioned(in: msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName())
        let isReply = !(msg.rootID ?? "").isEmpty || !(msg.parentID ?? "").isEmpty
        if isReply, let replied = topicStore.findBinding(forMessage: msg) {
            let repliedRoot = msg.rootID.flatMap { replied.isKnownRootMessageID($0) ? $0 : nil } ?? replied.rootMessageID
            if replied.layout(forRoot: repliedRoot) == .topic {
                return nil
            }
            if replied.paneID == group?.paneID {
                return (group, mentioned, true)
            }
        }
        return (group, mentioned, false)
    }

    /// Whether a flat group's message is addressed to the bot outright: it @mentions the bot, or it
    /// replies to the tab's card without naming one of the group's other bots instead.
    private func isExplicitlyAddressed(
        _ msg: FeishuInboundMessage,
        _ target: (group: FeishuGroupBinding?, mentioned: Bool, repliedToTab: Bool)
    ) async -> Bool {
        if target.mentioned { return true }
        guard target.repliedToTab else { return false }
        return !(await syncEngine.groupBotRoster.mentionsOnlyOtherBots(msg, mentionsThisBot: false))
    }

    /// Owner messages in a flat group: `/bind` and `/unbind`, and everything else addressed to the
    /// bot goes to the group's tab. Returns false to fall back to the launcher and topic flows,
    /// which is what an unbound group uses to start a session.
    private func handleFlatGroupOwnerMessage(_ msg: FeishuInboundMessage, trimmed: String) async -> Bool {
        guard let target = flatGroupTarget(for: msg) else { return false }
        let explicit = await isExplicitlyAddressed(msg, target)
        // Only a bound group takes messages without an @mention; starting a session still needs one.
        if !explicit {
            guard let group = target.group else { return false }
            if !(await takesUnmentionedGroupMessage(msg)) {
                let prefs = env.preferences()
                let plainMessage = prefs.groupMentionFree
                    && msg.mentions.isEmpty
                    && (msg.rootID ?? "").isEmpty
                    && (msg.parentID ?? "").isEmpty
                    && messageHasDeliverableContent(msg, trimmed: trimmed, binding: nil)
                    && !FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed)
                if plainMessage, await shouldPostMentionRequiredNotice(for: group) {
                    await replyMentionRequiredNotice(to: msg)
                }
                return true
            }
        }
        if let query = FeishuSlashCommand.parseBindQuery(trimmed) {
            await topicSharing.handleBindCommand(query: query, msg: msg)
            return true
        }
        if FeishuSlashCommand.isUnbindCommand(trimmed) {
            await topicSharing.handleUnbindCommand(msg: msg)
            return true
        }
        guard let group = target.group,
              !FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed) else {
            return false
        }
        guard messageHasDeliverableContent(msg, trimmed: trimmed, binding: topicStore.binding(for: group.paneID)) else {
            return true
        }
        if askCoordinator?.tryConsumeTextReply(msg, trimmed: trimmed, boundPaneID: group.paneID) == true {
            return true
        }
        await deliverToGroupTab(msg, trimmed: trimmed, group: group, grant: nil, explicit: explicit)
        return true
    }

    /// Non-owner messages in a bound flat group: granted members reach the tab; others who
    /// @mention the bot get a read-only notice, and their other messages are left alone.
    private func handleFlatGroupGuestMessage(_ msg: FeishuInboundMessage, preferences: FeishuBridgePreferences) async -> Bool {
        guard let target = flatGroupTarget(for: msg), let group = target.group else { return false }
        let grant = authPolicy.matchingCollaboratorGrant(
            openID: msg.senderOpenID,
            chatID: msg.chatID,
            binding: topicStore.binding(for: group.paneID),
            preferences: preferences,
            updatePreferences: env.updatePreferences
        )
        let explicit = await isExplicitlyAddressed(msg, target)
        if !explicit {
            guard grant != nil, await takesUnmentionedGroupMessage(msg) else { return false }
        }
        guard authPolicy.recordEventIDIfNew(msg.eventID) else { return true }
        if let grant {
            let trimmed = authPolicy.sanitizeInboundMessageText(msg, botOpenID: env.botOpenID(), botDisplayName: env.botDisplayName())
            guard messageHasDeliverableContent(msg, trimmed: trimmed, binding: topicStore.binding(for: group.paneID)) else {
                return true
            }
            await deliverToGroupTab(msg, trimmed: trimmed, group: group, grant: grant, explicit: explicit)
            return true
        }
        guard !msg.senderOpenID.isEmpty,
              authPolicy.shouldNotifyUnauthorizedUser(rootMessageID: msg.chatID, senderOpenID: msg.senderOpenID) else { return true }
        await postGroupNotice(
            to: msg,
            title: "🔒 \(L("Read-Only Group"))",
            tag: "L0",
            body: L("Only the session owner or granted collaborators can send prompts to this group's terminal tab. Ask the owner to grant you access with /grant.")
        )
        return true
    }

    /// Sends a message to the tab a flat group is bound to. A running agent gets it as a prompt
    /// (slash commands such as `/clear` and `/new` included); when the agent has exited, the owner's
    /// message starts the default agent again in the same tab with the message as its task.
    /// `explicit` is false for a message taken without an @mention: it never makes a collaborator's
    /// notice, and the owner's notices about a tab that can't take it are rate-limited.
    private func shouldPostMentionRequiredNotice(for group: FeishuGroupBinding) async -> Bool {
        let others = (await syncEngine.groupBotRoster.otherBots(inChat: group.chatID)) ?? []
        guard !others.isEmpty else { return false }
        let keys = Array(Set(others.map { bot -> String in
            let id = bot.openID.trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? bot.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : id
        })).sorted()
        let key = MentionRequiredNoticeKey(paneID: group.paneID, boundAt: group.boundAt, otherBots: keys)
        if mentionRequiredNotified[group.chatID] == key {
            return false
        }
        mentionRequiredNotified[group.chatID] = key
        return true
    }

    private func replyMentionRequiredNotice(to msg: FeishuInboundMessage) async {
        let botName = (env.botDisplayName() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = botName.isEmpty
            ? L("This group has other bots, so your message was not sent to the bound terminal tab. @mention the bot to send it, or send /primary with an @mention so this bot takes messages here without an @mention.")
            : L(format: "This group has other bots, so your message was not sent to the bound terminal tab. @%@ to send it, or send @%@ /primary so this bot takes messages here without an @mention.", botName, botName)
        await postGroupNotice(to: msg, title: "💬 \(L("Mention Required"))", tag: L("Not Delivered"), body: body)
    }

    private func deliverToGroupTab(
        _ msg: FeishuInboundMessage,
        trimmed: String,
        group: FeishuGroupBinding,
        grant: FeishuCollaboratorGrant?,
        explicit: Bool
    ) async {
        let serverOwned = env.serverManagesGroups()
        if !serverOwned && syncEngine.locatePane(group.paneID) == nil {
            // The message may arrive before the first tick has moved the binding to the restored tab.
            syncEngine.migrateRestoredGroupBindings()
        }
        let group = authoritativeGroupBinding(forChat: group.chatID) ?? group
        guard let (model, pane) = syncEngine.locatePane(group.paneID), !pane.isClosed, pane.exited == nil else {
            // When fugue-server owns flat groups, this app must never declare a tab closed or
            // unbind it from stale local state.
            guard !serverOwned else { return }
            await topicSharing.unbindGroup(chatID: group.chatID, announce: false)
            await postGroupNotice(
                to: msg,
                title: "📌 \(L("Terminal Tab Closed"))",
                tag: L("Unbound"),
                body: L("The terminal tab bound to this group has closed, so the group is no longer bound. Your next message starts a new session.")
            )
            return
        }

        let agentRunning = FeishuBridgeSyncEngine.isAgentRunningInForeground(pane)
        FeishuBridgeLogger.auth.notice("Group message \(msg.messageID, privacy: .public) goes to pane \(pane.id.uuidString, privacy: .public); agent running: \(agentRunning), pane busy: \(self.topicStore.inFlightPanes.contains(pane.id))")
        if agentRunning {
            var binding = topicStore.binding(for: pane.id)
            let layout = syncEngine.sessionLayout(forChatType: "group", chatID: group.chatID)
            if !FeishuBridgeSyncEngine.binding(binding, streamsInto: group.chatID, layout: layout) {
                // The tab's output streams elsewhere (or nowhere yet): bring it into this group.
                await topicSharing.sharePaneTopicToGroup(
                    pane: pane,
                    in: model,
                    targetChatID: group.chatID,
                    targetChatName: group.chatName,
                    grantGroupTalk: false,
                    previousBinding: binding,
                    sharerOpenID: msg.senderOpenID
                )
                binding = topicStore.binding(for: pane.id)
            }
            // A share that failed (or found the tab busy) leaves the old binding, which streams elsewhere.
            guard let binding, FeishuBridgeSyncEngine.binding(binding, streamsInto: group.chatID, layout: layout) else {
                await postGroupNotice(
                    to: msg,
                    title: "⚠️ \(L("Message Not Delivered"))",
                    tag: L("Failed"),
                    body: L("Could not publish this terminal tab to the group. Please try again.")
                )
                return
            }
            if let grant {
                await handleCollaboratorInboundMessage(msg, binding: binding, grant: grant)
            } else {
                await deliverOwnerMessage(msg, trimmed: trimmed, binding: binding, rootMessageID: binding.rootMessageID)
            }
            return
        }

        guard grant == nil else {
            guard explicit else { return }
            await postGroupNotice(
                to: msg,
                title: "⏹ \(L("Agent Not Running"))",
                tag: "L1",
                body: L("No agent is running in this group's terminal tab. Only the owner can start one.")
            )
            return
        }
        if !trimmed.isEmpty, FeishuBridgeSlashHandlers.parseSlashEscFollowUp(from: trimmed) != nil {
            guard explicit || shouldPostMentionFreeNotice(chatID: msg.chatID, senderOpenID: msg.senderOpenID) else { return }
            await postGroupNotice(
                to: msg,
                title: "⏹ \(L("Agent Not Running"))",
                tag: L("Idle"),
                body: L("No agent is running in this group's terminal tab, so /esc was not sent. Send your message without /esc to start a new session.")
            )
            return
        }
        let outcome: FeishuBridgeTopicSharing.RelaunchOutcome
        if let blocker = topicSharing.relaunchBlocker(for: pane) {
            if trimmed.isEmpty && msg.imageKeys.isEmpty && msg.fileAttachments.isEmpty && !explicit {
                return
            }
            outcome = blocker
        } else {
            let resolvedImages = await resolveImagesForBoundMessage(msg, binding: topicStore.binding(for: pane.id))
            if resolvedImages.allPaths.isEmpty && resolvedImages.allAttachments.isEmpty && resolvedImages.totalAttempted > 0 {
                await postMediaDownloadErrorCard(
                    error: resolvedImages.firstError,
                    isAttachmentOnly: resolvedImages.attemptedDownloadCount == 0 && resolvedImages.attemptedAttachmentCount > 0,
                    msg: msg,
                    binding: nil,
                    fallbackToOwnerMention: true
                )
                return
            }
            let effectivePrompt = Self.composePrompt(
                text: trimmed,
                imagePaths: resolvedImages.allPaths,
                attachments: resolvedImages.allAttachments
            )
            guard !effectivePrompt.isEmpty else { return }
            outcome = await topicSharing.relaunchAgent(
                in: pane,
                model: model,
                group: group,
                prompt: effectivePrompt,
                requesterOpenID: msg.senderOpenID
            )
        }
        if case .started = outcome { return }
        if case .manualResume(let agent) = outcome {
            // Every such message is answered: it was dropped, and the mention-free allowance may
            // already be spent (say on "still starting" just after the restart that restored it).
            await postGroupNotice(
                to: msg,
                title: "⚠️ \(L("Message Not Delivered"))",
                tag: L("Reopen by Hand"),
                body: agent.notDelivered
            )
            return
        }
        guard explicit || shouldPostMentionFreeNotice(chatID: msg.chatID, senderOpenID: msg.senderOpenID) else { return }
        switch outcome {
        case .started, .manualResume:
            break
        case .starting:
            await postGroupNotice(
                to: msg,
                title: "⏳ \(L("Agent Starting"))",
                tag: L("Starting"),
                body: L("The agent in this group's terminal tab is still starting. Send your message again in a moment.")
            )
        case .busy(let program):
            await postGroupNotice(
                to: msg,
                title: "⏹ \(L("Agent Not Running"))",
                tag: L("Busy"),
                body: L(format: "The terminal tab is running %@, not an agent, so Fugue did not type into it. Finish it in the terminal, or send /bind to choose another tab.", program)
            )
        case .paneBusy:
            await postGroupNotice(
                to: msg,
                title: "⚠️ \(L("Message Not Delivered"))",
                tag: L("Busy"),
                body: Self.paneBusyNoticeBody
            )
        case .failed:
            await postGroupNotice(
                to: msg,
                title: "⚠️ \(L("Message Not Delivered"))",
                tag: L("Failed"),
                body: L("Could not start an agent in this group's terminal tab. Please try again.")
            )
        }
    }

    /// How long the owner's mention-free messages to a tab that can't take them stay without a notice.
    static let mentionFreeNoticeInterval: TimeInterval = 120

    /// One notice per sender and group per interval for messages taken without an @mention.
    private func shouldPostMentionFreeNotice(chatID: String, senderOpenID: String, now: Date = Date()) -> Bool {
        let key = chatID + "|" + senderOpenID
        if let last = mentionFreeNoticeSentAt[key], now.timeIntervalSince(last) < Self.mentionFreeNoticeInterval {
            return false
        }
        mentionFreeNoticeSentAt[key] = now
        return true
    }

    private func postGroupNotice(to msg: FeishuInboundMessage, title: String, tag: String, body: String) async {
        guard let card = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: title,
            tagText: tag,
            tagColor: "neutral",
            bodyMarkdown: body,
            mentionOpenID: authPolicy.resolvedMentionOpenID(
                preferred: msg.senderOpenID,
                fallbackToOwner: false,
                preferences: env.preferences(),
                botOpenID: env.botOpenID()
            )
        ) else { return }
        await syncEngine.replyNoticeCard(to: msg, binding: nil, fallbackRootMessageID: "", cardData: card)
    }

    func handleCollaboratorInboundMessage(
        _ msg: FeishuInboundMessage,
        binding: FeishuTopicBinding,
        grant: FeishuCollaboratorGrant
    ) async {
        let botOpenID = env.botOpenID()
        let botDisplayName = env.botDisplayName()
        let trimmed = authPolicy.sanitizeInboundMessageText(msg, botOpenID: botOpenID, botDisplayName: botDisplayName)
        let parentID = (msg.parentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mayHaveQuotedImages = !parentID.isEmpty
            && parentID != msg.messageID
            && !binding.matchesMessageID(parentID)
        guard (!trimmed.isEmpty || !msg.imageKeys.isEmpty || !msg.fileAttachments.isEmpty || mayHaveQuotedImages),
              let (model, pane) = syncEngine.locatePane(binding.paneID),
              !FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: binding) else {
            return
        }

        if !trimmed.isEmpty && FeishuBridgeSlashHandlers.isSlashWebTerminalCommand(trimmed) {
            await slashHandlers.deliverWebTerminalLinkForBoundTopic(
                binding: binding,
                pane: pane,
                in: model,
                msg: msg,
                writableOverride: false,
                collaboratorGrant: grant
            )
            return
        }

        if !trimmed.isEmpty && (
            FeishuBridgeSlashHandlers.isCollaboratorCommand(trimmed)
                || FeishuSlashCommand.parseAuthCommandArgs(from: trimmed) != nil
                || FeishuBridgeSlashHandlers.parseSlashEscFollowUp(from: trimmed) != nil
                || FeishuBridgeSlashHandlers.parseSlashShareQuery(from: trimmed) != nil
                || FeishuBridgeSlashHandlers.parseSlashRelayInstruction(from: trimmed) != nil
        ) {
            let targetRoot = msg.rootID.flatMap { $0.isEmpty ? nil : $0 } ?? binding.rootMessageID
            if !targetRoot.isEmpty {
                do {
                    let statusData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                        title: L("Permission Notice"),
                        tagText: "L1",
                        tagColor: "orange",
                        bodyMarkdown: L("Collaborator access (L1) only allows replying in this thread and opening the read-only web terminal. Session creation, agent relay, topic sharing, and permission changes require the owner."),
                        mentionOpenID: authPolicy.resolvedMentionOpenID(
                            preferred: msg.senderOpenID,
                            fallbackToOwner: false,
                            preferences: env.preferences(),
                            botOpenID: botOpenID
                        )
                    )
                    await syncEngine.replyNoticeCard(
                        to: msg,
                        binding: binding,
                        fallbackRootMessageID: binding.rootMessageID,
                        cardData: statusData
                    )
                } catch {
                    FeishuBridgeLogger.sync.warning("Failed to build collaborator permission notice card: \(error.localizedDescription, privacy: .public)")
                }
            }
            return
        }

        let resolvedImages = await resolveImagesForBoundMessage(msg, binding: binding)
        if resolvedImages.allPaths.isEmpty && resolvedImages.allAttachments.isEmpty && resolvedImages.totalAttempted > 0 {
            await postMediaDownloadErrorCard(
                error: resolvedImages.firstError,
                isAttachmentOnly: resolvedImages.attemptedDownloadCount == 0,
                msg: msg,
                binding: binding,
                fallbackToOwnerMention: false
            )
            return
        }

        let effectivePrompt = Self.composePrompt(
            text: trimmed,
            imagePaths: resolvedImages.allPaths,
            attachments: resolvedImages.allAttachments
        )
        guard !effectivePrompt.isEmpty else { return }

        authPolicy.consumeCollaboratorQuotaIfNeeded(
            grantID: grant.id,
            preferences: env.preferences(),
            updatePreferences: env.updatePreferences
        )
        let delivered = await topicSharing.deliverPromptToBoundTopic(
            prompt: effectivePrompt,
            binding: binding,
            pane: pane,
            in: model,
            senderOpenID: msg.senderOpenID,
            replyRootMessageID: msg.rootID,
            replyChatID: msg.chatID,
            replyChatType: msg.chatType,
            sourceMessageID: msg.messageID
        )
        if !delivered {
            await postPaneBusyNotice(to: msg, binding: binding)
        }
    }

    func handleUnboundQuotedOrForwardedMessage(_ msg: FeishuInboundMessage) async {
        if msg.chatType != "p2p" && env.isScheduleDedicatedGroup(msg.chatID) {
            await topicSharing.replyDedicatedScheduleGroupNotice(to: msg)
            return
        }
        let prefs = env.preferences()
        let isThreadReply = !(msg.rootID ?? "").isEmpty || !(msg.parentID ?? "").isEmpty
        let refMessageID: String
        if isThreadReply {
            let pid = (msg.parentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rid = (msg.rootID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            refMessageID = !pid.isEmpty ? pid : rid
        } else {
            refMessageID = msg.messageID
        }

        let snapshot: FeishuQuotedMessageSnapshot?
        if !refMessageID.isEmpty {
            snapshot = await messaging.fetchMessageSnapshot(messageID: refMessageID, preferences: prefs)
        } else {
            snapshot = nil
        }

        var quotedPaths: [String] = []
        var directPaths: [String] = []
        var quotedAttachments: [FeishuDownloadedAttachment] = []
        var directAttachments: [FeishuDownloadedAttachment] = []
        var attemptedImageDownloads = 0
        var attemptedFileDownloads = 0
        var firstDownloadError: Error?

        if !refMessageID.isEmpty,
           let cached = cachedImagePaths(forMessageID: refMessageID, chatID: msg.chatID),
           !cached.isEmpty {
            quotedPaths = cached
        } else if let snapshotRefs = snapshot?.imageReferences, !snapshotRefs.isEmpty {
            let result = await downloadImageReferences(snapshotRefs, preferences: prefs)
            attemptedImageDownloads += result.attempted
            if firstDownloadError == nil { firstDownloadError = result.firstError }
            quotedPaths = result.paths
            if !result.paths.isEmpty && !refMessageID.isEmpty {
                cacheImagePaths(result.paths, forMessageID: refMessageID, chatID: msg.chatID)
            }
        }

        if !refMessageID.isEmpty,
           let cached = cachedAttachments(forMessageID: refMessageID, chatID: msg.chatID),
           !cached.isEmpty {
            quotedAttachments = cached
        } else if let snapshotFiles = snapshot?.fileAttachments, !snapshotFiles.isEmpty {
            let result = await downloadFileReferences(snapshotFiles, preferences: prefs)
            attemptedFileDownloads += result.attempted
            if firstDownloadError == nil { firstDownloadError = result.firstError }
            quotedAttachments = result.attachments
            if !result.attachments.isEmpty && !refMessageID.isEmpty {
                cacheAttachments(result.attachments, forMessageID: refMessageID, chatID: msg.chatID)
            }
        }

        if !msg.imageReferences.isEmpty {
            let result = await downloadImageReferences(msg.imageReferences, preferences: prefs)
            attemptedImageDownloads += result.attempted
            if firstDownloadError == nil { firstDownloadError = result.firstError }
            directPaths = result.paths
            if !result.paths.isEmpty {
                cacheImagePaths(result.paths, forMessageID: msg.messageID, chatID: msg.chatID)
            }
        }

        if !msg.fileAttachments.isEmpty {
            let result = await downloadFileReferences(msg.fileAttachments, preferences: prefs)
            attemptedFileDownloads += result.attempted
            if firstDownloadError == nil { firstDownloadError = result.firstError }
            directAttachments = result.attachments
            if !result.attachments.isEmpty {
                cacheAttachments(result.attachments, forMessageID: msg.messageID, chatID: msg.chatID)
            }
        }

        let detectedPaneID = snapshot?.embeddedPaneID ?? msg.embeddedPaneID
        let rawUserInstruction = isThreadReply ? FeishuBridgeSlashHandlers.extractLauncherPrompt(from: msg.text) : ""
        let userInstruction = Self.composePrompt(
            text: rawUserInstruction,
            imagePaths: directPaths,
            attachments: directAttachments
        )

        if let paneID = detectedPaneID,
           let (sourceSession, sourcePane) = syncEngine.locatePane(paneID),
           !sourcePane.isClosed,
           FeishuBridgeSyncEngine.isAgentCandidatePane(sourcePane) {
            let combinedImages = Self.deduplicatedPaths(quotedPaths + directPaths)
            let combinedAttachments = Self.deduplicatedAttachments(quotedAttachments + directAttachments)
            let relayInstruction = Self.composePrompt(
                text: rawUserInstruction,
                imagePaths: combinedImages,
                attachments: combinedAttachments
            )
            _ = await slashHandlers.presentRelayLauncher(
                sourcePane: sourcePane,
                in: sourceSession,
                chatID: msg.chatID,
                chatType: msg.chatType,
                creatorOpenID: msg.senderOpenID,
                initialPrompt: relayInstruction
            )
            return
        }

        let fallbackInline = isThreadReply ? "" : msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSnapshotText = snapshot?.extractedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseContext = trimmedSnapshotText.isEmpty ? fallbackInline : trimmedSnapshotText
        let quotedMediaLines = quotedPaths + quotedAttachments.map(Self.formatAttachmentDescriptor)
        let extractedContext: String
        if quotedMediaLines.isEmpty {
            extractedContext = baseContext
        } else if baseContext.isEmpty {
            extractedContext = quotedMediaLines.joined(separator: "\n")
        } else {
            extractedContext = "\(baseContext)\n\(quotedMediaLines.joined(separator: "\n"))"
        }

        if extractedContext.isEmpty && userInstruction.isEmpty && (attemptedImageDownloads + attemptedFileDownloads) > 0 {
            await postMediaDownloadErrorCard(
                error: firstDownloadError,
                isAttachmentOnly: attemptedImageDownloads == 0,
                msg: msg,
                binding: nil,
                fallbackToOwnerMention: true
            )
            return
        }

        var draft = slashHandlers.makeDefaultLauncherDraft(
            chatID: msg.chatID,
            chatType: msg.chatType,
            creatorOpenID: msg.senderOpenID,
            initialPrompt: userInstruction
        )
        if !extractedContext.isEmpty {
            draft.quotedContext = extractedContext
        }
        _ = await slashHandlers.postLauncherDraftCard(draft, fallbackOpenID: msg.senderOpenID)
    }

    // MARK: - Inbound Image & Attachment Resolution & Prompt Composition

    static func composePrompt(text: String, imagePaths: [String]) -> String {
        composePrompt(text: text, imagePaths: imagePaths, attachments: [])
    }

    static func composePrompt(
        text: String,
        imagePaths: [String],
        attachments: [FeishuDownloadedAttachment]
    ) -> String {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let uniquePaths = deduplicatedPaths(imagePaths)
        let uniqueAttachments = deduplicatedAttachments(attachments)
        guard !uniquePaths.isEmpty || !uniqueAttachments.isEmpty else { return cleanText }

        if uniqueAttachments.isEmpty {
            if cleanText.isEmpty {
                let prefix = uniquePaths.count == 1
                    ? L("Please inspect this image:")
                    : L("Please inspect these images:")
                return "\(prefix) \(uniquePaths.joined(separator: " "))"
            }
            if cleanText.contains("\n") || cleanText.contains("\r") {
                return "\(cleanText)\n\(uniquePaths.joined(separator: "\n"))"
            }
            return "\(cleanText) \(uniquePaths.joined(separator: " "))"
        }

        let attachmentDescriptors = uniqueAttachments.map(formatAttachmentDescriptor)
        let mediaParts = uniquePaths + attachmentDescriptors
        if cleanText.isEmpty {
            let prefix = mediaParts.count == 1
                ? L("Please inspect this attachment:")
                : L("Please inspect these attachments:")
            return "\(prefix)\n\(mediaParts.joined(separator: "\n"))"
        }
        return "\(cleanText)\n\(mediaParts.joined(separator: "\n"))"
    }

    static func formatAttachmentDescriptor(_ attachment: FeishuDownloadedAttachment) -> String {
        switch attachment.kind {
        case .audio:
            if let ms = attachment.durationMs, ms > 0 {
                let secs = Double(ms) / 1000.0
                return String(format: "[Attached audio (%.1fs): %@]", secs, attachment.url.path)
            }
            return "[Attached audio: \(attachment.url.path)]"
        case .file:
            return "[Attached file (\(attachment.fileName)): \(attachment.url.path)]"
        }
    }

    private static func deduplicatedAttachments(_ attachments: [FeishuDownloadedAttachment]) -> [FeishuDownloadedAttachment] {
        var seen = Set<String>()
        var result: [FeishuDownloadedAttachment] = []
        for item in attachments where seen.insert(item.url.path).inserted {
            result.append(item)
        }
        return result
    }

    private static func deduplicatedPaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in paths {
            let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    private func messageHasDeliverableContent(
        _ msg: FeishuInboundMessage,
        trimmed: String,
        binding: FeishuTopicBinding?
    ) -> Bool {
        if !trimmed.isEmpty || !msg.imageKeys.isEmpty || !msg.fileAttachments.isEmpty {
            return true
        }
        let parentID = (msg.parentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parentID.isEmpty, parentID != msg.messageID else { return false }
        return binding?.matchesMessageID(parentID) != true
    }

    private func resolveImagesForBoundMessage(
        _ msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async -> InboundImageResolution {
        let prefs = env.preferences()
        var resolution = InboundImageResolution()

        if !msg.imageReferences.isEmpty {
            let direct = await downloadImageReferences(msg.imageReferences, preferences: prefs)
            resolution.directPaths = direct.paths
            resolution.attemptedDownloadCount += direct.attempted
            if resolution.firstError == nil { resolution.firstError = direct.firstError }
            if !direct.paths.isEmpty {
                cacheImagePaths(direct.paths, forMessageID: msg.messageID, chatID: msg.chatID)
            }
        } else {
            cacheImagePaths([], forMessageID: msg.messageID, chatID: msg.chatID)
        }

        if !msg.fileAttachments.isEmpty {
            let directFiles = await downloadFileReferences(msg.fileAttachments, preferences: prefs)
            resolution.directAttachments = directFiles.attachments
            resolution.attemptedAttachmentCount += directFiles.attempted
            if resolution.firstError == nil { resolution.firstError = directFiles.firstError }
            if !directFiles.attachments.isEmpty {
                cacheAttachments(directFiles.attachments, forMessageID: msg.messageID, chatID: msg.chatID)
            }
        } else {
            cacheAttachments([], forMessageID: msg.messageID, chatID: msg.chatID)
        }

        let parentID = (msg.parentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !parentID.isEmpty && parentID != msg.messageID {
            let cachedImages = cachedImagePaths(forMessageID: parentID, chatID: msg.chatID)
            let cachedFiles = cachedAttachments(forMessageID: parentID, chatID: msg.chatID)
            if let cachedImages {
                resolution.quotedPaths = cachedImages
            }
            if let cachedFiles {
                resolution.quotedAttachments = cachedFiles
            }
            if (cachedImages == nil || cachedFiles == nil), binding?.matchesMessageID(parentID) != true {
                if let snapshot = await messaging.fetchMessageSnapshot(messageID: parentID, preferences: prefs) {
                    if cachedImages == nil {
                        if !snapshot.imageReferences.isEmpty {
                            let quoted = await downloadImageReferences(snapshot.imageReferences, preferences: prefs)
                            resolution.quotedPaths = quoted.paths
                            resolution.attemptedDownloadCount += quoted.attempted
                            if resolution.firstError == nil { resolution.firstError = quoted.firstError }
                            if !quoted.paths.isEmpty {
                                cacheImagePaths(quoted.paths, forMessageID: parentID, chatID: msg.chatID)
                            }
                        } else {
                            cacheImagePaths([], forMessageID: parentID, chatID: msg.chatID)
                        }
                    }
                    if cachedFiles == nil {
                        if !snapshot.fileAttachments.isEmpty {
                            let quoted = await downloadFileReferences(snapshot.fileAttachments, preferences: prefs)
                            resolution.quotedAttachments = quoted.attachments
                            resolution.attemptedAttachmentCount += quoted.attempted
                            if resolution.firstError == nil { resolution.firstError = quoted.firstError }
                            if !quoted.attachments.isEmpty {
                                cacheAttachments(quoted.attachments, forMessageID: parentID, chatID: msg.chatID)
                            }
                        } else {
                            cacheAttachments([], forMessageID: parentID, chatID: msg.chatID)
                        }
                    }
                } else {
                    if cachedImages == nil { cacheImagePaths([], forMessageID: parentID, chatID: msg.chatID) }
                    if cachedFiles == nil { cacheAttachments([], forMessageID: parentID, chatID: msg.chatID) }
                }
            }
        }

        return resolution
    }

    private func downloadFileReferences(
        _ references: [FeishuFileReference],
        preferences: FeishuBridgePreferences
    ) async -> (attachments: [FeishuDownloadedAttachment], attempted: Int, firstError: Error?) {
        var uniqueRefs: [FeishuFileReference] = []
        var seen = Set<FeishuFileReference>()
        for ref in references {
            guard !ref.messageID.isEmpty, !ref.fileKey.isEmpty else { continue }
            if seen.insert(ref).inserted && uniqueRefs.count < FeishuInboundAttachmentDownloader.defaultMaxAttachmentsPerMessage {
                uniqueRefs.append(ref)
            }
        }
        guard !uniqueRefs.isEmpty else { return ([], 0, nil) }

        var attachments: [FeishuDownloadedAttachment] = []
        var firstError: Error?
        for ref in uniqueRefs {
            do {
                let downloaded = try await messaging.downloadMessageFile(
                    messageID: ref.messageID,
                    fileKey: ref.fileKey,
                    fileName: ref.fileName,
                    kind: ref.kind,
                    durationMs: ref.durationMs,
                    preferences: preferences
                )
                attachments.append(downloaded)
            } catch {
                if firstError == nil { firstError = error }
                FeishuBridgeLogger.transport.warning(
                    "Failed to download Feishu attachment \(ref.fileKey, privacy: .public) for message \(ref.messageID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return (attachments, uniqueRefs.count, firstError)
    }

    private func pruneExpiredAttachmentCache(now: Date = Date()) {
        recentInboundAttachments = recentInboundAttachments.filter { now.timeIntervalSince($0.value.savedAt) <= Self.cachedImageTTL }
        if recentInboundAttachments.count > Self.maxCachedImageEntries {
            let overflow = recentInboundAttachments.count - Self.maxCachedImageEntries
            let oldestKeys = recentInboundAttachments
                .sorted { $0.value.savedAt < $1.value.savedAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                recentInboundAttachments.removeValue(forKey: key)
            }
        }
    }

    private func cacheAttachments(_ attachments: [FeishuDownloadedAttachment], forMessageID messageID: String, chatID: String) {
        let cleanID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }
        pruneExpiredAttachmentCache()
        recentInboundAttachments[cleanID] = CachedInboundAttachments(
            chatID: chatID,
            attachments: attachments,
            savedAt: Date()
        )
    }

    private func cachedAttachments(forMessageID messageID: String, chatID: String) -> [FeishuDownloadedAttachment]? {
        let cleanID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return nil }
        pruneExpiredAttachmentCache()
        guard let entry = recentInboundAttachments[cleanID] else { return nil }
        if !entry.chatID.isEmpty && !chatID.isEmpty && entry.chatID != chatID {
            return nil
        }
        if entry.attachments.isEmpty {
            return []
        }
        let existing = entry.attachments.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        guard !existing.isEmpty else {
            recentInboundAttachments.removeValue(forKey: cleanID)
            return nil
        }
        return existing
    }

    private func downloadImageReferences(
        _ references: [FeishuImageReference],
        preferences: FeishuBridgePreferences
    ) async -> (paths: [String], attempted: Int, firstError: Error?) {
        var uniqueRefs: [FeishuImageReference] = []
        var seen = Set<FeishuImageReference>()
        for ref in references {
            guard !ref.messageID.isEmpty, !ref.imageKey.isEmpty else { continue }
            if seen.insert(ref).inserted && uniqueRefs.count < FeishuInboundImageDownloader.defaultMaxImagesPerMessage {
                uniqueRefs.append(ref)
            }
        }
        guard !uniqueRefs.isEmpty else { return ([], 0, nil) }

        var paths: [String] = []
        var firstError: Error?
        for ref in uniqueRefs {
            do {
                let downloaded = try await messaging.downloadMessageImage(
                    messageID: ref.messageID,
                    imageKey: ref.imageKey,
                    preferences: preferences
                )
                paths.append(downloaded.url.path)
            } catch {
                if firstError == nil { firstError = error }
                FeishuBridgeLogger.transport.warning(
                    "Failed to download Feishu image \(ref.imageKey, privacy: .public) for message \(ref.messageID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return (paths, uniqueRefs.count, firstError)
    }

    private func pruneExpiredImageCache(now: Date = Date()) {
        recentInboundImages = recentInboundImages.filter { now.timeIntervalSince($0.value.savedAt) <= Self.cachedImageTTL }
        if recentInboundImages.count > Self.maxCachedImageEntries {
            let overflow = recentInboundImages.count - Self.maxCachedImageEntries
            let oldestKeys = recentInboundImages
                .sorted { $0.value.savedAt < $1.value.savedAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                recentInboundImages.removeValue(forKey: key)
            }
        }
    }

    private func cacheImagePaths(_ paths: [String], forMessageID messageID: String, chatID: String) {
        let cleanID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }
        pruneExpiredImageCache()
        recentInboundImages[cleanID] = CachedInboundImages(
            chatID: chatID,
            paths: paths,
            savedAt: Date()
        )
    }

    private func cachedImagePaths(forMessageID messageID: String, chatID: String) -> [String]? {
        let cleanID = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return nil }
        pruneExpiredImageCache()
        guard let entry = recentInboundImages[cleanID] else { return nil }
        if !entry.chatID.isEmpty && !chatID.isEmpty && entry.chatID != chatID {
            return nil
        }
        if entry.paths.isEmpty {
            return []
        }
        let existing = entry.paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else {
            recentInboundImages.removeValue(forKey: cleanID)
            return nil
        }
        return existing
    }

    private func postMediaDownloadErrorCard(
        error: Error?,
        isAttachmentOnly: Bool,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?,
        fallbackToOwnerMention: Bool
    ) async {
        let detail = error?.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultTitle = isAttachmentOnly ? L("Attachment Download Failed") : L("Image Download Failed")
        let defaultBody = isAttachmentOnly
            ? L("Could not download the attachment from Feishu. Please try sending it again.")
            : L("Could not download the image from Feishu. Please try sending it again.")
        let body = detail.isEmpty ? defaultBody : detail
        if let binding {
            do {
                let cardData = try FeishuStreamingCardBuilder.buildLauncherStatusCardData(
                    title: "⚠️ \(defaultTitle)",
                    tagText: L("Error"),
                    tagColor: "red",
                    bodyMarkdown: body,
                    mentionOpenID: authPolicy.resolvedMentionOpenID(
                        preferred: msg.senderOpenID,
                        fallbackToOwner: fallbackToOwnerMention,
                        preferences: env.preferences(),
                        botOpenID: env.botOpenID()
                    )
                )
                await syncEngine.replyNoticeCard(
                    to: msg,
                    binding: binding,
                    fallbackRootMessageID: binding.rootMessageID,
                    cardData: cardData
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to build media download error card: \(error.localizedDescription, privacy: .public)")
            }
            return
        }

        await slashHandlers.postStatusReply(
            title: "⚠️ \(defaultTitle)",
            tagText: L("Error"),
            tagColor: "red",
            bodyMarkdown: body,
            msg: msg,
            binding: nil
        )
    }
}
