import Foundation
import FugueCodingAgents

/// Handles live topic sharing/migration to Feishu groups (`/share` & Share-to-Group picker),
/// interactive Session/Relay Launcher card callbacks, and prompt/input delivery to bound panes.
@MainActor
final class FeishuBridgeTopicSharing {
    /// The first prompt of an agent started from a quoted or forwarded Feishu message: the
    /// message's context under a marker, then the user's instructions (or, without any, a request
    /// to handle the context). English whatever the UI language (user decision 2026-12-19); the
    /// server writes the same (`quoted_launch_prompt`, fugue-feishu bridge/launcher.rs). Before, it
    /// was Chinese (`[飞书引用/转发上下文]` … `[任务指令]`); nothing reads these markers back.
    nonisolated static func quotedLaunchPrompt(quoted: String, prompt: String) -> String {
        prompt.isEmpty
            ? "\(quotedContextMark)\n\(quoted)\n\n\(quotedContextOnlyRequest)"
            : "\(quotedContextMark)\n\(quoted)\n\n\(quotedTaskMark)\n\(prompt)"
    }

    nonisolated static let quotedContextMark = "[Quoted/forwarded Feishu context]"
    nonisolated static let quotedTaskMark = "[Task instructions]"
    nonisolated static let quotedContextOnlyRequest = "Read the context above, then analyze it and handle it."

    struct Environment {
        let preferences: () -> FeishuBridgePreferences
        let updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
        let botDisplayName: () -> String?
        let botOpenID: () -> String?
        let discoveredChats: () -> [FeishuDiscoveredChat]
        let setDiscoveredChats: ([FeishuDiscoveredChat]) -> Void
        let hasGroupAllMessageScope: () -> Bool?
        let setHasGroupAllMessageScope: (Bool?) -> Void
        var isScheduleDedicatedGroup: (String) -> Bool = { _ in false }
        var onScheduledAgentObservedRunning: (UUID) -> Void = { _ in }
        var onScheduledAgentDidNotStart: (UUID) async -> Void = { _ in }
    }

    let topicStore: FeishuTopicStore
    let authPolicy: FeishuBridgeAuthPolicy
    let syncEngine: FeishuBridgeSyncEngine
    let slashHandlers: FeishuBridgeSlashHandlers
    let messaging: FeishuBridgeMessaging
    let env: Environment

    /// Private prompt-file store (`0700` dir, `0600` files) used to pass non-empty launch prompts
    /// via `"$(/bin/cat '/path/to/<uuid>.txt')"` so typed shell lines stay short (<512 bytes).
    var launchPromptStore: FeishuLaunchPromptStore

    /// Optional hooks injected by AppDelegate and unit tests to observe prompts and create sessions/tabs.
    var textDeliveryObserver: ((UUID, String, Bool) -> Void)?
    var keyDeliveryObserver: ((UUID, String) -> Void)?
    /// Test hook invoked inside `capturePreviousSessionMetadata` to deterministically exercise
    /// concurrent unbind while metadata resolution is suspended off-main.
    var onCapturePreviousSessionMetadataForTesting: (() async -> Void)?
    var sessionCreator: ((String, String?) -> WorkspaceModel?)?
    var scopedSessionCreator: ((WorkspaceModel?, String, String?) -> WorkspaceModel?)?
    var backgroundSessionCreator: ((String, String?) -> WorkspaceModel?)?
    var windowCreator: ((String, String?) -> WorkspaceModel?)?
    var paneSpawner: ((WorkspaceModel, String, String?) -> TerminalPane?)?
    var paneSpawnerWithFocus: ((WorkspaceModel, String, String?, Bool) -> TerminalPane?)?

    /// Settle timing between sending `Esc` and typing the follow-up instruction for `/esc <prompt>`.
    var interruptFollowUpMinDelay: TimeInterval = 0.25
    var interruptFollowUpSettleTimeout: TimeInterval = 1.8
    var interruptFollowUpPollInterval: TimeInterval = 0.12

    /// Shell readiness wait configuration before typing a launch command into a newly opened pane.
    var shellReadinessTimeout: TimeInterval = 20.0
    var shellReadinessPollInterval: TimeInterval = 0.05
    var shellReadinessSettleDelay: TimeInterval = 0.05
    var shellNoIntegrationQuietInterval: TimeInterval = 0.25
    var shellReadinessProbe: ((TerminalPane) -> Bool)?

    /// Post-submit launch confirmation configuration (window 1 -> retry Enter -> window 2).
    var agentLaunchConfirmTimeout: TimeInterval = 20.0
    var agentLaunchConfirmPollInterval: TimeInterval = 0.2
    var agentStartupCheckProvider: ((TerminalPane) -> Bool)?

    /// Injectable clock & sleep hooks for deterministic launch readiness/confirmation tests.
    var launchClock: () -> Date = Date.init
    var launchSleep: ((TimeInterval) async -> Void)?

    struct PendingLocalClearCandidate {
        let token: UUID
        let paneID: UUID
        let command: String
        let isBareClear: Bool
        let submittedAt: Date
        let preSubmitGeneration: UInt64
        let preSubmitScreenLines: [String]
        let preSubmitSessionKey: String?
        let preSubmitTabTitle: String
        let preSubmitAgentName: String
        let preSubmitDisplayPath: String
        let detectedAgent: CodingAgent?
        var previousSession: ClearedSessionMetadata
        var task: Task<Void, Never>?
    }

    /// Confirmation timing & deduplication seams for local CLI clear detection.
    var localClearConfirmationDelay: TimeInterval = 0.45
    var localClearConfirmationRetryDelay: TimeInterval = 0.45
    var localClearDedupWindow: TimeInterval = 4.0
    var pendingLocalClears: [UUID: PendingLocalClearCandidate] = [:]

    private var launchConfirmationTasks: [UUID: Task<Void, Never>] = [:]
    private var launchConfirmationGenerations: [UUID: UInt64] = [:]

    deinit {
        for task in launchConfirmationTasks.values {
            task.cancel()
        }
        launchConfirmationTasks.removeAll()
        for entry in pendingLocalClears.values {
            entry.task?.cancel()
        }
        pendingLocalClears.removeAll()
    }

    init(
        topicStore: FeishuTopicStore,
        authPolicy: FeishuBridgeAuthPolicy,
        syncEngine: FeishuBridgeSyncEngine,
        slashHandlers: FeishuBridgeSlashHandlers,
        messaging: FeishuBridgeMessaging,
        environment: Environment,
        launchPromptStore: FeishuLaunchPromptStore = FeishuLaunchPromptStore()
    ) {
        self.topicStore = topicStore
        self.authPolicy = authPolicy
        self.syncEngine = syncEngine
        self.slashHandlers = slashHandlers
        self.messaging = messaging
        self.env = environment
        self.launchPromptStore = launchPromptStore
    }

    // MARK: - Live Topic Sharing / Migration to Another Group (`/share` & `📤 Share to Group…`)

    func resolveAvailableGroupChats() async -> [FeishuDiscoveredChat] {
        do {
            let fresh = try await messaging.listChats(preferences: env.preferences(), limit: 50)
            if !fresh.isEmpty {
                env.setDiscoveredChats(fresh)
                return fresh
            }
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to list Feishu chats for topic sharing: \(error.localizedDescription, privacy: .public)")
        }
        return env.discoveredChats()
    }

    func handleOpenSharePicker(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        guard let (session, pane, binding) = slashHandlers.resolveRelaySourcePane(for: action) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Agent window is no longer open.")
            )
        }
        let chats = await resolveAvailableGroupChats()
        let posted = await postShareTopicPickerCard(
            pane: pane,
            in: session,
            binding: binding,
            chats: chats,
            fallbackChatID: action.openChatID,
            fallbackOpenID: action.operatorOpenID
        )
        guard posted else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Could not open group picker card.")
            )
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Opened group share picker.")
        )
    }

    func postShareTopicPickerCard(
        pane: TerminalPane,
        in session: WorkspaceModel,
        binding: FeishuTopicBinding?,
        chats: [FeishuDiscoveredChat],
        fallbackChatID: String,
        fallbackOpenID: String
    ) async -> Bool {
        let prefs = env.preferences()
        let currentChatID = binding?.chatID ?? ""
        let options = [FeishuLauncherOption(value: Self.newGroupOptionValue, label: "➕ \(L("New Group"))")]
            + chats.map { chat -> FeishuLauncherOption in
                let suffix = (!currentChatID.isEmpty && chat.id == currentChatID) ? " · \(L("Current"))" : ""
                return FeishuLauncherOption(value: chat.id, label: "👥 \(chat.name)\(suffix)")
            }
        let defaultTarget = chats.first(where: { $0.id != currentChatID })?.id ?? Self.newGroupOptionValue
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()

        let replyInThread = !(binding?.rootMessageID ?? "").isEmpty
        let pickerData: Data
        do {
            pickerData = try FeishuStreamingCardBuilder.buildShareTopicPickerCardData(
                agentName: agentName,
                workspaceName: session.workspaceName,
                displayPath: displayPath,
                blockID: blockID,
                groupOptions: options,
                selectedGroupValue: defaultTarget,
                mentionOpenID: replyInThread
                    ? authPolicy.resolvedMentionOpenID(preferred: fallbackOpenID, preferences: prefs, botOpenID: env.botOpenID())
                    : nil
            )
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to build share topic picker card: \(error.localizedDescription, privacy: .public)")
            return false
        }

        if let binding, !binding.rootMessageID.isEmpty {
            return await syncEngine.sendSessionCardWithRetry(for: binding, cardData: pickerData) != nil
        }

        let receiveIDOverride: String?
        let receiveTypeOverride: String?
        if !fallbackChatID.isEmpty {
            receiveIDOverride = fallbackChatID
            receiveTypeOverride = FeishuReceiveIDType.chatID.rawValue
        } else if !fallbackOpenID.isEmpty {
            receiveIDOverride = fallbackOpenID
            receiveTypeOverride = FeishuReceiveIDType.openID.rawValue
        } else {
            receiveIDOverride = nil
            receiveTypeOverride = nil
        }
        do {
            _ = try await messaging.postCard(
                cardData: pickerData,
                preferences: prefs,
                receiveIDOverride: receiveIDOverride,
                receiveIDTypeOverride: receiveTypeOverride
            )
            return true
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to post share topic picker card: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func handleShareTopicCancel(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let messageID = action.openMessageID
        let cancelledCard = FeishuStreamingCardBuilder.buildLauncherStatusCardObject(
            title: "📤 \(L("Share Topic to Group"))",
            tagText: L("Cancelled"),
            tagColor: "neutral",
            bodyMarkdown: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("Topic share cancelled.")))</font>"
        )
        if !messageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: cancelledCard, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch share-topic cancel card \(messageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Cancelled"),
            cardObject: cancelledCard
        )
    }

    func handleShareTopicSubmit(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        guard let (session, pane, binding) = slashHandlers.resolveRelaySourcePane(for: action) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Agent window is no longer open.")
            )
        }
        var targetChatID = (action.formValue["target_chat_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetChatID.isEmpty else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: L("Please select a target Feishu group.")
            )
        }
        let rawGrant = (action.formValue["grant_group_talk"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let grantTalk = (rawGrant == "1" || rawGrant == "true" || rawGrant == "yes")

        if env.preferences().trimmedOwnerOpenID.isEmpty, !action.operatorOpenID.isEmpty {
            env.updatePreferences { $0.ownerOpenID = action.operatorOpenID }
        }

        let targetChatName: String
        if targetChatID == Self.newGroupOptionValue {
            do {
                let created = try await createGroupChat(
                    for: pane,
                    in: session,
                    ownerOpenID: env.preferences().trimmedOwnerOpenID.isEmpty ? action.operatorOpenID : env.preferences().trimmedOwnerOpenID
                )
                targetChatID = created.id
                targetChatName = created.name
            } catch {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "error",
                    toastContent: L(format: "Could not create a Feishu group (the bot needs the im:chat:create permission): %@", error.localizedDescription)
                )
            }
        } else {
            if env.isScheduleDedicatedGroup(targetChatID) {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "error",
                    toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
                )
            }
            let chats = await resolveAvailableGroupChats()
            targetChatName = chats.first(where: { $0.id == targetChatID })?.name ?? targetChatID
        }

        guard let _ = await sharePaneTopicToGroup(
            pane: pane,
            in: session,
            targetChatID: targetChatID,
            targetChatName: targetChatName,
            grantGroupTalk: grantTalk,
            previousBinding: binding,
            sharerOpenID: action.operatorOpenID
        ) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Failed to publish topic card to the selected group.")
            )
        }

        let permNote = grantTalk
            ? L("Group members can reply in the shared thread (L1 collaboration, read-only web terminal).")
            : L("Read-only for group members until you run `/grant @member` in that thread.")
        var doneLines = [
            "✅ **\(FeishuStreamingCardBuilder.escapeMarkdownInline(targetChatName))**",
            "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(permNote))</font>"
        ]
        if await syncEngine.groupRequiresBotMention(isGroup: true, chatID: targetChatID) {
            let mentionTip: String
            let botName = env.botDisplayName() ?? ""
            switch (botName.isEmpty, syncEngine.groupMentionScopeMissing) {
            case (false, true):
                mentionTip = L(format: "Tip: Reply with @%@ inside the group thread to send prompts (or enable im:message.group_msg in Feishu Console for @-free replies).", botName)
            case (true, true):
                mentionTip = L("Tip: @mention the bot when replying inside the group thread to send prompts (or enable im:message.group_msg in Feishu Console for @-free replies).")
            case (false, false):
                mentionTip = L(format: "Tip: Reply with @%@ inside the group thread to send prompts.", botName)
            case (true, false):
                mentionTip = L("Tip: @mention the bot when replying inside the group thread to send prompts.")
            }
            doneLines.append("<font color='grey'>💡 \(FeishuStreamingCardBuilder.escapeMarkdownInline(mentionTip))</font>")
        }
        let doneCard = FeishuStreamingCardBuilder.buildLauncherStatusCardObject(
            title: "📤 \(L("Shared Topic to Group"))",
            tagText: L("Shared"),
            tagColor: "green",
            bodyMarkdown: doneLines.joined(separator: "\n")
        )
        if !action.openMessageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: doneCard, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: action.openMessageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch share-topic completion card \(action.openMessageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "success",
            toastContent: L(format: "Shared live topic to %@", targetChatName),
            cardObject: doneCard
        )
    }

    func handleSlashShareInTopic(
        query: String,
        binding: FeishuTopicBinding?,
        pane: TerminalPane,
        in session: WorkspaceModel,
        msg: FeishuInboundMessage
    ) async {
        let chats = await resolveAvailableGroupChats()

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            _ = await postShareTopicPickerCard(
                pane: pane,
                in: session,
                binding: binding,
                chats: chats,
                fallbackChatID: msg.chatID,
                fallbackOpenID: msg.senderOpenID
            )
            return
        }

        var tokens = trimmedQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var grantTalk = false
        if let last = tokens.last?.lowercased(),
           ["grant", "l1", "协作", "允许对话"].contains(last),
           tokens.count > 1 {
            grantTalk = true
            tokens.removeLast()
        }
        let searchKey = tokens.joined(separator: " ")

        let matchedChat: FeishuDiscoveredChat?
        if Self.isNewGroupRequest(searchKey) {
            let owner = env.preferences().trimmedOwnerOpenID.isEmpty ? msg.senderOpenID : env.preferences().trimmedOwnerOpenID
            do {
                matchedChat = try await createGroupChat(for: pane, in: session, ownerOpenID: owner)
            } catch {
                await slashHandlers.postStatusReply(
                    title: "📤 \(L("Share Topic to Group"))",
                    tagText: L("Failed"),
                    tagColor: "red",
                    bodyMarkdown: L(format: "Could not create a Feishu group (the bot needs the im:chat:create permission): %@", error.localizedDescription),
                    msg: msg,
                    binding: binding
                )
                return
            }
        } else if searchKey.hasPrefix("oc_") {
            matchedChat = chats.first(where: { $0.id == searchKey }) ?? FeishuDiscoveredChat(id: searchKey, name: searchKey)
        } else {
            matchedChat = chats.first(where: { $0.name.caseInsensitiveCompare(searchKey) == .orderedSame })
                ?? chats.first(where: { $0.name.localizedCaseInsensitiveContains(searchKey) })
        }

        guard let targetChat = matchedChat else {
            _ = await postShareTopicPickerCard(
                pane: pane,
                in: session,
                binding: binding,
                chats: chats,
                fallbackChatID: msg.chatID,
                fallbackOpenID: msg.senderOpenID
            )
            return
        }

        if env.isScheduleDedicatedGroup(targetChat.id) {
            await slashHandlers.postStatusReply(
                title: "⏰ \(L("Scheduled Task Group"))",
                tagText: L("Dedicated"),
                tagColor: "orange",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage),
                msg: msg,
                binding: binding
            )
            return
        }

        if env.preferences().trimmedOwnerOpenID.isEmpty, !msg.senderOpenID.isEmpty {
            env.updatePreferences { $0.ownerOpenID = msg.senderOpenID }
        }

        _ = await sharePaneTopicToGroup(
            pane: pane,
            in: session,
            targetChatID: targetChat.id,
            targetChatName: targetChat.name,
            grantGroupTalk: grantTalk,
            previousBinding: binding,
            sharerOpenID: msg.senderOpenID
        )
    }

    func replyDedicatedScheduleGroupNotice(to msg: FeishuInboundMessage) async {
        guard let cardData = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: "⏰ \(L("Scheduled Task Group"))",
            tagText: L("Dedicated"),
            tagColor: "orange",
            bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage),
            mentionOpenID: authPolicy.resolvedMentionOpenID(
                preferred: msg.senderOpenID,
                fallbackToOwner: false,
                preferences: env.preferences(),
                botOpenID: env.botOpenID()
            )
        ) else { return }
        if !msg.messageID.isEmpty {
            _ = await syncEngine.replyCardInPlace(to: msg, cardData: cardData)
        } else {
            await slashHandlers.postStatusReply(
                title: "⏰ \(L("Scheduled Task Group"))",
                tagText: L("Dedicated"),
                tagColor: "orange",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage),
                msg: msg,
                binding: nil
            )
        }
    }

    @discardableResult
    func sharePaneTopicToGroup(
        pane: TerminalPane,
        in model: WorkspaceModel,
        targetChatID: String,
        targetChatName: String,
        grantGroupTalk: Bool,
        previousBinding: FeishuTopicBinding?,
        sharerOpenID: String? = nil,
        layoutOverride: FeishuSessionLayout? = nil
    ) async -> String? {
        guard !env.isScheduleDedicatedGroup(targetChatID) else {
            return nil
        }
        guard await topicStore.waitForPaneIdleAndLock(pane.id, timeout: topicStore.inboundPaneLockTimeout) else {
            return nil
        }
        defer { topicStore.unlockPane(pane.id) }

        // Callers read the binding before waiting for the pane; another message or the sync tick may
        // have replaced it since, so work from the current one.
        let previousBinding = topicStore.binding(for: pane.id)
        let shareLayout = layoutOverride ?? syncEngine.sessionLayout(forChatType: "group", chatID: targetChatID)
        if shareLayout == .flat,
           FeishuBridgeSyncEngine.binding(previousBinding, streamsInto: targetChatID, layout: .flat),
           let current = previousBinding {
            await bindGroupRecord(chatID: targetChatID, chatName: targetChatName, paneID: pane.id)
            return current.rootMessageID
        }

        if env.hasGroupAllMessageScope() == nil,
           let granted = await messaging.probeGroupAllMessageScope(chatID: targetChatID, preferences: env.preferences()) {
            env.setHasGroupAllMessageScope(granted)
        }

        let prefs = env.preferences()
        let (rawActivityLines, cleanLines) = syncEngine.captureTerminalLinesForSync(from: pane)
        let effectiveState = FeishuBridgeSyncEngine.resolveEffectiveActivityState(
            from: pane,
            activityLines: rawActivityLines,
            pendingTurnSentAt: previousBinding?.pendingTurnSentAt
        )
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: previousBinding?.agentName)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let workspaceName = model.workspaceName
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let mentionID = authPolicy.resolvedMentionOpenID(
            preferred: sharerOpenID ?? previousBinding?.notifyOpenID,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )

        let webOpts = syncEngine.webTerminalCardOptions(
            for: pane.id,
            chatType: "group",
            chatID: targetChatID
        )
        let requiresMention = await syncEngine.groupRequiresBotMention(isGroup: true, chatID: targetChatID)

        let newRootID: String
        do {
            let rootCardData = try FeishuStreamingCardBuilder.buildTopicRootCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                workspaceName: workspaceName,
                displayPath: displayPath,
                activityState: effectiveState,
                blockID: blockID,
                allowInboundControl: allowInbound,
                webTerminalURL: webOpts.url,
                enableWebTerminalCallback: webOpts.enableCallback,
                enableShareToGroupCallback: allowInbound,
                requiresGroupBotMention: requiresMention,
                botMentionName: env.botDisplayName(),
                mentionScopeMissing: syncEngine.groupMentionScopeMissing,
                layout: shareLayout,
                customTitle: previousBinding?.customTopicTitle
            )
            newRootID = try await messaging.postCard(
                cardData: rootCardData,
                preferences: prefs,
                receiveIDOverride: targetChatID,
                receiveIDTypeOverride: FeishuReceiveIDType.chatID.rawValue
            )
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to publish shared topic root card to \(targetChatID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }

        var buffer = FeishuTerminalStreamBuffer()
        buffer.initializeOnBind(cleanLines: cleanLines, initialCardID: nil)
        let deltaLines = buffer.ingest(cleanLines: cleanLines)
        let displayOptions = prefs.outputDisplayOptions
        let classifiedSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
            lines: deltaLines,
            displayOptions: displayOptions
        )
        let segments = classifiedSegments.map(\.text)

        var newBinding = FeishuTopicBinding(
            paneID: pane.id,
            blockID: blockID,
            rootMessageID: newRootID,
            streamingMessageID: newRootID,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            agentName: agentName,
            displayPath: displayPath,
            activityState: effectiveState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            viewOptions: previousBinding?.viewOptions,
            pendingTurnPrompt: previousBinding?.pendingTurnPrompt,
            previousTurnPromptBaseline: previousBinding?.previousTurnPromptBaseline,
            pendingTurnSentAt: previousBinding?.pendingTurnSentAt,
            historicalCardIDs: previousBinding?.historicalCardIDs,
            chatID: targetChatID,
            chatType: "group",
            turnLaunchCommand: previousBinding?.turnLaunchCommand,
            notifyOpenID: mentionID,
            pendingCompletionNotifyOpenID: previousBinding?.pendingCompletionNotifyOpenID,
            pendingCompletionIsLocalTurn: previousBinding?.pendingCompletionIsLocalTurn,
            pendingTurnStartedAt: previousBinding?.pendingTurnStartedAt,
            hasObservedTurnWorkingOrOutput: previousBinding?.hasObservedTurnWorkingOrOutput,
            rootChatsByMessageID: previousBinding?.rootChatsByMessageID,
            rootChatTypesByMessageID: previousBinding?.rootChatTypesByMessageID,
            hasObservedForegroundAgent: previousBinding?.hasObservedForegroundAgent,
            launchedFromShellAt: previousBinding?.launchedFromShellAt,
            autoAssignedPaneLabel: previousBinding?.autoAssignedPaneLabel
        )
        newBinding.rootLayoutsByMessageID = previousBinding?.rootLayoutsByMessageID
        newBinding.scheduledTaskID = previousBinding?.scheduledTaskID
        newBinding.customTopicTitle = previousBinding?.customTopicTitle
        if let prev = previousBinding, !prev.rootMessageID.isEmpty {
            newBinding.recordRootThread(
                messageID: prev.rootMessageID,
                chatID: prev.chatID,
                chatType: prev.chatType,
                layout: prev.activeLayout
            )
        }
        newBinding.recordRootThread(
            messageID: newRootID,
            chatID: targetChatID,
            chatType: "group",
            layout: shareLayout
        )
        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = segments.joined(separator: "\u{1E}")

        let initialCount = classifiedSegments.isEmpty ? 1 : min(classifiedSegments.count, FeishuBridgeSyncEngine.maxNewRepliesPerTick)
        for idx in 0..<initialCount {
            let classified: FeishuClassifiedSegment? = idx < classifiedSegments.count ? classifiedSegments[idx] : nil
            let segText = classified?.text ?? ""
            let segNumber = idx + 1
            let isSealed = idx < segments.count - 1
            let cardState: FeishuAgentActivityState = isSealed ? .done : effectiveState
            guard let segCardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: cardState,
                terminalText: segText,
                segmentIndex: segNumber,
                isSealed: isSealed,
                pendingPrompt: nil,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil,
                preclassifiedVisibleItems: classified?.visibleItems,
                displayOptions: displayOptions
            ) else {
                break
            }
            let sig = FeishuTopicStore.segmentPayloadSignature(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: cardState,
                terminalText: segText,
                segmentIndex: segNumber,
                isSealed: isSealed,
                pendingPrompt: nil,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil
            )
            if let replyID = await syncEngine.sendSessionCardWithRetry(for: newBinding, cardData: segCardData) {
                buffer.segmentCardIDs.append(replyID)
                buffer.recordSentPayload(sig, forCardID: replyID, isSealed: isSealed)
                newBinding.appendHistoricalCardID(replyID)
                newBinding.streamingMessageID = replyID
                topicStore.applyBindingTailState(
                    binding: &newBinding,
                    paneID: pane.id,
                    rawSignature: sig,
                    segmentIndex: segNumber,
                    pendingPrompt: nil,
                    mentionOpenID: nil,
                    terminalText: segText
                )
            } else {
                break
            }
        }

        topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = buffer
        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
        topicStore.paneStates[pane.id]?.lastSyncedSnapshot = nil
        topicStore.setBinding(newBinding, for: pane.id)
        syncEngine.ensureTickTimer()
        topicStore.persistBindings(immediate: true)

        if grantGroupTalk {
            env.updatePreferences { next in
                next.collaboratorGrants.removeAll { existing in
                    existing.granteeOpenID == "*" &&
                    existing.scope == .topic &&
                    existing.paneID == pane.id
                }
                next.collaboratorGrants.append(FeishuCollaboratorGrant(
                    granteeOpenID: "*",
                    granteeName: targetChatName,
                    scope: .topic,
                    chatID: targetChatID,
                    rootMessageID: newRootID,
                    paneID: pane.id
                ))
            }
        }

        if let prevRoot = previousBinding?.rootMessageID,
           !prevRoot.isEmpty,
           prevRoot != newRootID,
           let noteData = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
               title: "📤 \(L("Topic Migrated to Group"))",
               tagText: L("Shared"),
               tagColor: "blue",
               bodyMarkdown: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L(format: "Live terminal streaming has been shared and bound to group \"%@\".", targetChatName)))</font>",
               mentionOpenID: nil
           ) {
            _ = await syncEngine.sendSessionCardWithRetry(for: newBinding, rootMessageID: prevRoot, cardData: noteData)
        }

        // In a flat group the moved session becomes the group's terminal tab.
        if shareLayout == .flat {
            await bindGroupRecord(chatID: targetChatID, chatName: targetChatName, paneID: pane.id)
        }
        return newRootID
    }

    // MARK: - Session & Relay Launcher Interactive Callbacks

    func handleLauncherSessionChange(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let messageID = action.openMessageID
        var draft = slashHandlers.activeLaunchers[messageID] ?? slashHandlers.makeDefaultLauncherDraft(
            messageID: messageID,
            chatID: action.openChatID,
            chatType: "",
            creatorOpenID: action.operatorOpenID,
            initialPrompt: ""
        )
        let effectiveDraftChatID = !draft.chatID.isEmpty ? draft.chatID : action.openChatID
        if draft.chatType != "p2p" && env.isScheduleDedicatedGroup(effectiveDraftChatID) {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
            )
        }
        let chosen = action.value["option"] ?? ""
        if chosen == "new_session" {
            draft.sessionSelection = .createNew
        } else if chosen == "new_window" {
            draft.sessionSelection = .createNewWindow
        } else if chosen.hasPrefix("session:"),
                  let uuid = UUID(uuidString: String(chosen.dropFirst("session:".count))) {
            draft.sessionSelection = .existing(uuid)
            if let matched = slashHandlers.liveLauncherSessions().first(where: { $0.controlID == uuid }) {
                let rawDir = matched.focusedPane?.currentDirectory() ?? matched.initialDirectory
                draft.customDirectory = FeishuBridgeSlashHandlers.abbreviateHomePath(rawDir)
            }
        }

        let catalog = await slashHandlers.resolveCatalogForLauncher(agent: draft.selectedAgent, messageID: messageID)
        let cardObject = slashHandlers.buildLauncherCardObject(for: &draft, catalog: catalog)
        slashHandlers.storeLauncherDraft(draft)
        if !messageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: cardObject, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launcher session card \(messageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Updated Session selection."),
            cardObject: cardObject
        )
    }

    func handleLauncherAgentChange(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let messageID = action.openMessageID
        var draft = slashHandlers.activeLaunchers[messageID] ?? slashHandlers.makeDefaultLauncherDraft(
            messageID: messageID,
            chatID: action.openChatID,
            chatType: "",
            creatorOpenID: action.operatorOpenID,
            initialPrompt: ""
        )
        let effectiveDraftChatID = !draft.chatID.isEmpty ? draft.chatID : action.openChatID
        if draft.chatType != "p2p" && env.isScheduleDedicatedGroup(effectiveDraftChatID) {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
            )
        }
        if let nextAgent = FeishuLauncherAgent(rawValue: action.value["option"] ?? ""),
           nextAgent != draft.selectedAgent {
            draft.selectedAgent = nextAgent
            draft.modelSelection = FeishuAgentModelCatalog.defaultModelSentinel
            draft.customModel = ""
            draft.selectedEffort = FeishuAgentModelCatalog.defaultEffortSentinel
        }

        let catalog = await slashHandlers.resolveCatalogForLauncher(agent: draft.selectedAgent, messageID: messageID)
        let cardObject = slashHandlers.buildLauncherCardObject(for: &draft, catalog: catalog)
        slashHandlers.storeLauncherDraft(draft)
        if !messageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: cardObject, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launcher agent card \(messageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Updated Agent selection."),
            cardObject: cardObject
        )
    }

    func handleLauncherModelChange(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let messageID = action.openMessageID
        var draft = slashHandlers.activeLaunchers[messageID] ?? slashHandlers.makeDefaultLauncherDraft(
            messageID: messageID,
            chatID: action.openChatID,
            chatType: "",
            creatorOpenID: action.operatorOpenID,
            initialPrompt: ""
        )
        let effectiveDraftChatID = !draft.chatID.isEmpty ? draft.chatID : action.openChatID
        if draft.chatType != "p2p" && env.isScheduleDedicatedGroup(effectiveDraftChatID) {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
            )
        }
        let chosen = (action.value["option"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty {
            draft.modelSelection = chosen
        }

        let catalog = await slashHandlers.resolveCatalogForLauncher(agent: draft.selectedAgent, messageID: messageID)
        let cardObject = slashHandlers.buildLauncherCardObject(for: &draft, catalog: catalog)
        slashHandlers.storeLauncherDraft(draft)
        if !messageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: cardObject, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launcher model card \(messageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Updated Model selection."),
            cardObject: cardObject
        )
    }

    func handleLauncherCancel(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        let messageID = action.openMessageID
        let wasRelay = slashHandlers.activeLaunchers[messageID]?.relaySource != nil
        slashHandlers.removeLauncherDraft(for: messageID)
        let cancelTitle = wasRelay ? "⇄ \(L("Agent Relay"))" : L("New Session")
        let cancelBody = wasRelay ? L("Agent relay cancelled.") : L("Session creation cancelled.")
        let cancelledCard = FeishuStreamingCardBuilder.buildLauncherStatusCardObject(
            title: cancelTitle,
            tagText: L("Cancelled"),
            tagColor: "neutral",
            bodyMarkdown: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(cancelBody))</font>"
        )
        if !messageID.isEmpty {
            do {
                let cardData = try JSONSerialization.data(withJSONObject: cancelledCard, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: messageID, cardData: cardData, preferences: env.preferences())
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launcher cancel card \(messageID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "info",
            toastContent: L("Cancelled"),
            cardObject: cancelledCard
        )
    }

    func spawnPaneInNewTab(in model: WorkspaceModel, cwd: String, label: String?, focus: Bool = true) -> TerminalPane? {
        if let paneSpawnerWithFocus {
            return paneSpawnerWithFocus(model, cwd, label, focus)
        }
        if let paneSpawner {
            return paneSpawner(model, cwd, label)
        }
        return model.newTab(cwd: cwd, label: label, focus: focus, feishuRouteBehavior: .none)
    }

    func createNewFugueSession(
        directory: String,
        sessionName: String?,
        anchorSession: WorkspaceModel? = nil,
        focus: Bool = true
    ) -> WorkspaceModel? {
        let cleanName = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = (cleanName?.isEmpty == false) ? cleanName : nil
        if !focus, let backgroundSessionCreator {
            return backgroundSessionCreator(directory, effectiveName)
        }
        if let scopedSessionCreator {
            return scopedSessionCreator(anchorSession, directory, effectiveName)
        }
        if let sessionCreator {
            return sessionCreator(directory, effectiveName)
        }
        if let anchor = anchorSession ?? slashHandlers.liveLauncherSessions().first {
            return anchor.createSession(name: effectiveName, cwd: directory, select: focus)
        }
        return nil
    }

    func createNewFugueWindow(directory: String, sessionName: String?) -> WorkspaceModel? {
        let cleanName = sessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = (cleanName?.isEmpty == false) ? cleanName : nil
        if let windowCreator {
            return windowCreator(directory, effectiveName)
        }
        if let sessionCreator {
            return sessionCreator(directory, effectiveName)
        }
        return nil
    }

    static func appendRelayRecord(_ record: AgentRelayRecord, to session: WorkspaceModel) {
        session.recordAgentRelay(record)
    }

    func handleLauncherSubmit(_ action: FeishuInboundCardAction) async -> [String: Any]? {
        if env.preferences().trimmedOwnerOpenID.isEmpty,
           !action.operatorOpenID.isEmpty,
           authPolicy.isOwnerCardAction(action, preferences: env.preferences()) {
            env.updatePreferences { $0.ownerOpenID = action.operatorOpenID }
        }
        let messageID = action.openMessageID
        var draft = slashHandlers.activeLaunchers[messageID] ?? slashHandlers.makeDefaultLauncherDraft(
            messageID: messageID,
            chatID: action.openChatID,
            chatType: "",
            creatorOpenID: action.operatorOpenID,
            initialPrompt: ""
        )
        let effectiveDraftChatID = !draft.chatID.isEmpty ? draft.chatID : action.openChatID
        if draft.chatType != "p2p" && env.isScheduleDedicatedGroup(effectiveDraftChatID) {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: FeishuScheduleRouting.dedicatedScheduleGroupRejectionMessage
            )
        }

        let prompt = (action.formValue["prompt"] ?? draft.initialPrompt)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedAgent = FeishuLauncherAgent(rawValue: action.formValue["agent"] ?? "") ?? draft.selectedAgent
        let modelChoice = (action.formValue["model"] ?? draft.modelSelection)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCustomModel = (action.formValue["custom_model"] ?? draft.customModel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEffort = (action.formValue["effort"] ?? draft.selectedEffort)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawRelayRole = (action.formValue["relay_role"] ?? draft.relayRole.rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedRelayRole = AgentRelayRolePreset(rawValue: rawRelayRole) ?? draft.relayRole
        let rawCWD = (action.formValue["custom_cwd"] ?? draft.customDirectory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let customSessionName = (action.formValue["session_name"] ?? draft.customSessionName)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let catalog = slashHandlers.currentOrFallbackCatalog(for: selectedAgent)
        let capability = FeishuAgentModelCatalog.capability(
            for: selectedAgent,
            modelSelection: modelChoice,
            catalog: catalog
        )

        let resolvedModel: String?
        if modelChoice == FeishuAgentModelCatalog.customModelSentinel {
            guard !rawCustomModel.isEmpty else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Please enter a custom model ID.")
                )
            }
            guard FeishuAgentModelCatalog.isSafeModelID(rawCustomModel) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Invalid custom model ID.")
                )
            }
            resolvedModel = rawCustomModel
        } else if modelChoice.isEmpty || modelChoice == FeishuAgentModelCatalog.defaultModelSentinel {
            resolvedModel = nil
        } else {
            guard FeishuAgentModelCatalog.isSafeModelID(modelChoice) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Invalid custom model ID.")
                )
            }
            resolvedModel = modelChoice
        }

        let resolvedEffort: String?
        if rawEffort.isEmpty || rawEffort == FeishuAgentModelCatalog.defaultEffortSentinel || capability.efforts.isEmpty {
            resolvedEffort = nil
        } else if capability.efforts.contains(rawEffort)
                    || (modelChoice == FeishuAgentModelCatalog.customModelSentinel && FeishuAgentModelCatalog.isSafeEffort(rawEffort)) {
            resolvedEffort = rawEffort
        } else {
            resolvedEffort = nil
        }

        let resolvedFastMode: Bool
        if capability.supportsFastMode {
            if let rawFast = action.formValue["fast_mode"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                resolvedFastMode = (rawFast == "1" || rawFast == "true" || rawFast == "yes")
            } else {
                resolvedFastMode = draft.fastMode
            }
        } else {
            resolvedFastMode = false
        }

        draft.initialPrompt = prompt
        draft.selectedAgent = selectedAgent
        draft.modelSelection = modelChoice.isEmpty ? FeishuAgentModelCatalog.defaultModelSentinel : modelChoice
        draft.customModel = rawCustomModel
        draft.selectedEffort = resolvedEffort ?? FeishuAgentModelCatalog.defaultEffortSentinel
        draft.fastMode = resolvedFastMode
        draft.relayRole = resolvedRelayRole
        draft.customDirectory = rawCWD
        draft.customSessionName = customSessionName
        slashHandlers.storeLauncherDraft(draft)

        var relayContext: (sourceSession: WorkspaceModel, sourcePane: TerminalPane, packet: AgentRelayPacket, relaySource: FeishuLauncherRelaySource)?
        if let relaySource = draft.relaySource {
            guard let (sourceSession, sourcePane) = syncEngine.locatePane(relaySource.sourcePaneID),
                  !sourcePane.isClosed else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Agent window is no longer open.")
                )
            }
            let rawSourceViewport = syncEngine.captureTerminalText(from: sourcePane)
            let packet = await AgentRelayBuilder.buildPacketAsync(
                from: sourcePane,
                in: sourceSession,
                target: selectedAgent.relayHarness,
                disposition: .newTab,
                role: resolvedRelayRole,
                customInstruction: prompt,
                preferences: sourceSession.agentRelayPreferences,
                viewportOverride: rawSourceViewport
            )
            guard !sourceSession.isClosed, !sourcePane.isClosed else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Agent window is no longer open.")
                )
            }
            relayContext = (sourceSession, sourcePane, packet, relaySource)
        }

        if env.preferences().defaultLauncherAgent != selectedAgent.rawValue {
            env.updatePreferences { $0.defaultLauncherAgent = selectedAgent.rawValue }
        }

        let desiredTabLabel: String = relayContext != nil
            ? "\(selectedAgent.displayName) · \(L(resolvedRelayRole.badge))"
            : selectedAgent.displayName

        let targetSession: WorkspaceModel
        let targetPane: TerminalPane
        let resolvedTargetCWD: String

        switch draft.sessionSelection {
        case .createNew, .createNewWindow:
            let creatingWindow = (draft.sessionSelection == .createNewWindow)
            let expandedDir = FeishuBridgeSlashHandlers.expandUserPath(rawCWD)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L(format: "Directory does not exist: %@", rawCWD.isEmpty ? expandedDir : rawCWD)
                )
            }
            let anchor: WorkspaceModel? = (relayContext?.sourceSession.isClosed == false) ? relayContext?.sourceSession : nil
            let created = creatingWindow
                ? createNewFugueWindow(directory: expandedDir, sessionName: customSessionName)
                : createNewFugueSession(directory: expandedDir, sessionName: customSessionName, anchorSession: anchor)
            guard let createdSession = created else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "error",
                    toastContent: L(creatingWindow ? "Failed to create Fugue Window." : "Failed to create Fugue Session.")
                )
            }
            if let existingInitialPane = createdSession.focusedPane, !existingInitialPane.isClosed {
                if !createdSession.tabs.isEmpty {
                    createdSession.tabs[0].label = desiredTabLabel
                }
                targetPane = existingInitialPane
            } else if let spawned = spawnPaneInNewTab(in: createdSession, cwd: expandedDir, label: desiredTabLabel) {
                targetPane = spawned
            } else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "error",
                    toastContent: L("Failed to create terminal Tab.")
                )
            }
            targetSession = createdSession
            resolvedTargetCWD = expandedDir

        case .existing(let sessionID):
            let sessions = slashHandlers.liveLauncherSessions()
            guard let session = sessions.first(where: { $0.controlID == sessionID }) ?? sessions.first else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: L("Selected Session is no longer open.")
                )
            }
            session.selectSession(session.controlID)
            let cwd: String
            if let relayContext, session.controlID == relayContext.sourceSession.controlID {
                let srcDir = relayContext.sourcePane.currentDirectory()
                cwd = srcDir.isEmpty ? session.initialDirectory : srcDir
            } else {
                cwd = session.focusedPane?.currentDirectory() ?? session.initialDirectory
            }
            guard let spawned = spawnPaneInNewTab(in: session, cwd: cwd, label: desiredTabLabel) else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "error",
                    toastContent: L("Failed to create terminal Tab.")
                )
            }
            targetSession = session
            targetPane = spawned
            resolvedTargetCWD = cwd
        }

        slashHandlers.removeLauncherDraft(for: messageID)

        await topicStore.waitForPaneIdleAndLock(targetPane.id)
        defer { topicStore.unlockPane(targetPane.id) }

        let baselineCleanLines = syncEngine.captureCleanedTerminalLines(from: targetPane)
        _ = try? targetPane.setLabel(desiredTabLabel)

        let effectiveLaunchPrompt: String
        let effectivePendingPrompt: String?

        if let relayContext {
            let packet = relayContext.packet
            let sameWorkingDir = URL(fileURLWithPath: packet.cwd).standardizedFileURL.path
                == URL(fileURLWithPath: resolvedTargetCWD).standardizedFileURL.path
            let packetPathRef: String?
            if sameWorkingDir {
                packetPathRef = packet.preferredRelativePacketPath
            } else if let savedLatest = packet.savedFilePath {
                packetPathRef = URL(fileURLWithPath: savedLatest)
                    .deletingLastPathComponent()
                    .appendingPathComponent(packet.archiveFileName)
                    .path
            } else {
                packetPathRef = nil
            }
            effectiveLaunchPrompt = packet.buildKickoffPrompt(relativeFilePath: packetPathRef)

            let record = AgentRelayRecord(
                sourcePaneID: relayContext.sourcePane.id,
                targetPaneID: targetPane.id,
                sourceAgentLabel: packet.sourceAgentLabel,
                targetHarness: selectedAgent.relayHarness,
                role: resolvedRelayRole,
                disposition: .newTab,
                customInstruction: prompt,
                packetPath: packetPathRef ?? packet.savedFilePath
            )
            Self.appendRelayRecord(record, to: relayContext.sourceSession)
            if targetSession.controlID != relayContext.sourceSession.controlID {
                Self.appendRelayRecord(record, to: targetSession)
            }

            let summaryHead = "⇄ \(L(format: "Relay from %@", relayContext.relaySource.sourceAgentName)) · \(L(resolvedRelayRole.badge))"
            effectivePendingPrompt = prompt.isEmpty ? summaryHead : "\(summaryHead) — \(prompt)"
        } else if let qCtx = draft.quotedContext?.trimmingCharacters(in: .whitespacesAndNewlines), !qCtx.isEmpty {
            effectiveLaunchPrompt = Self.quotedLaunchPrompt(quoted: qCtx, prompt: prompt)
            effectivePendingPrompt = prompt.isEmpty ? "📎 \(L("Attached quoted/forwarded context"))" : prompt
        } else {
            effectiveLaunchPrompt = prompt
            effectivePendingPrompt = prompt.isEmpty ? nil : prompt
        }

        guard let launched = await launchAgentAndBindTopic(
            selectedAgent: selectedAgent,
            resolvedModel: resolvedModel,
            resolvedEffort: resolvedEffort,
            resolvedFastMode: resolvedFastMode,
            effectiveLaunchPrompt: effectiveLaunchPrompt,
            effectivePendingPrompt: effectivePendingPrompt,
            targetPane: targetPane,
            targetSession: targetSession,
            chatID: draft.chatID,
            chatType: draft.chatType,
            requesterOpenID: action.operatorOpenID.isEmpty ? draft.creatorOpenID : action.operatorOpenID,
            messageID: messageID,
            baselineCleanLines: baselineCleanLines,
            desiredTabLabel: desiredTabLabel
        ) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "error",
                toastContent: L("Failed to initialize Feishu topic card.")
            )
        }
        let rootCardObject = launched.rootCardObject
        let agentName = launched.agentName
        let workspaceName = launched.workspaceName
        // A session started from a flat group becomes the tab that group is bound to.
        if launched.binding.activeLayout == .flat, let groupID = launched.binding.chatID {
            await bindGroupRecord(chatID: groupID, chatName: "", paneID: targetPane.id)
        }

        let successToast = relayContext != nil
            ? L(format: "Relayed to %@", agentName)
            : L(format: "Started %@ in %@", agentName, workspaceName)

        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "success",
            toastContent: successToast,
            cardObject: rootCardObject
        )
    }

    struct LaunchedTopic {
        let binding: FeishuTopicBinding
        let rootCardObject: [String: Any]
        let agentName: String
        let workspaceName: String
    }

    /// Builds a short shell launch command for `agent`. When `initialPrompt` is non-empty after trimming,
    /// writes it to a private `0600` file (and prunes expired >24h files) so the typed shell line uses
    /// `"$(/bin/cat '/path/to/<uuid>.txt')"` and stays well under macOS `MAX_CANON` (1024 bytes).
    /// When `timeZoneID` is provided (scheduled tasks only), prefixes `TZ='<tz>' ` using POSIX single-quoting.
    func prepareLaunchCommand(
        for agent: FeishuLauncherAgent,
        model: String?,
        effort: String?,
        fastMode: Bool,
        initialPrompt: String,
        timeZoneID: String? = nil
    ) -> String {
        let baseCommand: String
        let trimmedPrompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty {
            baseCommand = agent.buildLaunchCommandLine(
                model: model,
                effort: effort,
                fastMode: fastMode,
                initialPrompt: nil
            )
        } else {
            do {
                let fileURL = try launchPromptStore.writePromptAndCleanup(trimmedPrompt, referenceDate: launchClock())
                baseCommand = agent.buildLaunchCommandLine(
                    model: model,
                    effort: effort,
                    fastMode: fastMode,
                    initialPrompt: nil,
                    promptFilePath: fileURL.path
                )
            } catch {
                FeishuBridgeLogger.sync.warning(
                    "Failed to write launch prompt file; falling back to inline prompt: \(error.localizedDescription, privacy: .public)"
                )
                baseCommand = agent.buildLaunchCommandLine(
                    model: model,
                    effort: effort,
                    fastMode: fastMode,
                    initialPrompt: trimmedPrompt
                )
            }
        }
        return Self.prefixLaunchCommandWithTimeZone(baseCommand, timeZoneID: timeZoneID)
    }

    nonisolated static func prefixLaunchCommandWithTimeZone(_ command: String, timeZoneID: String?) -> String {
        guard let tz = timeZoneID?.trimmingCharacters(in: .whitespacesAndNewlines), !tz.isEmpty else {
            return command
        }
        return "TZ=\(CodingAgent.shellSingleQuoted(tz)) \(command)"
    }

    /// For a conversation reopened only by hand (`manualResume`) this is just the line that prints
    /// how, which starts nothing; `relaunchAgent` answers such a tab's messages instead of typing it.
    func prepareResumeCommand(
        for restored: SessionRestoreSnapshot.Agent,
        initialPrompt: String
    ) -> String? {
        guard restored.resumeCommand(initialPrompt: nil) != nil else { return nil }
        let trimmedPrompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return restored.resumeCommand(initialPrompt: nil)
        }
        do {
            let fileURL = try launchPromptStore.writePromptAndCleanup(trimmedPrompt, referenceDate: launchClock())
            return restored.resumeCommand(initialPrompt: nil, promptFilePath: fileURL.path)
        } catch {
            FeishuBridgeLogger.sync.warning(
                "Failed to write resume prompt file; falling back to inline prompt: \(error.localizedDescription, privacy: .public)"
            )
            return restored.resumeCommand(initialPrompt: trimmedPrompt)
        }
    }

    private func sleepForLaunch(_ interval: TimeInterval) async {
        let clamped = max(0, interval)
        guard clamped > 0 else {
            await Task.yield()
            return
        }
        if let launchSleep {
            await launchSleep(clamped)
        } else {
            let ns = UInt64((clamped * 1_000_000_000).rounded(.up))
            try? await Task.sleep(nanoseconds: ns)
        }
    }

    /// Waits until `pane`'s shell is ready to receive typed input (OSC 133;A prompt start for integrated
    /// shells, or settled foreground prompt for non-integrated shells), bounded by `shellReadinessTimeout`.
    /// Returns `true` when readiness was observed (or non-shell/closed), `false` on timeout.
    @discardableResult
    func waitForShellReady(for pane: TerminalPane) async -> Bool {
        let result = await waitForShellReadyDetailed(for: pane)
        return result.ready
    }

    private func waitForShellReadyDetailed(for pane: TerminalPane) async -> (ready: Bool, didWait: Bool) {
        let timeout = max(0, shellReadinessTimeout)
        let pollInterval = max(0.005, shellReadinessPollInterval)
        let start = launchClock()
        var lastObservedGeneration: UInt64? = nil
        var quietSince: Date? = nil
        var didWait = false

        while true {
            if Task.isCancelled || pane.isClosed || pane.exited != nil {
                return (true, didWait)
            }

            let now = launchClock()
            if let probe = shellReadinessProbe {
                if probe(pane) {
                    return (true, didWait)
                }
            } else if !pane.starting {
                if pane.hasObservedShellPrompt {
                    if !pane.isRootProcessInteractiveShell() || pane.isForegroundInteractiveShell(live: true) {
                        if didWait, shellReadinessSettleDelay > 0 {
                            await sleepForLaunch(shellReadinessSettleDelay)
                        }
                        return (true, didWait)
                    }
                } else if pane.expectsShellIntegrationPrompt {
                    // Integrated shell (e.g. zsh / bash with Fugue shell integration):
                    // wait for OSC 133;A (`hasObservedShellPrompt`) until `shellReadinessTimeout`.
                } else if !pane.launchedAsShell && !pane.isRootProcessInteractiveShell() {
                    return (true, didWait)
                } else {
                    if pane.isForegroundInteractiveShell(live: true) {
                        let gen = pane.terminalGeneration
                        let hasVisiblePrompt = gen > 0
                            && !pane.viewportText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if hasVisiblePrompt {
                            if lastObservedGeneration != gen {
                                lastObservedGeneration = gen
                                let alreadyQuiet = now.timeIntervalSince(pane.lastActivityAt) >= shellNoIntegrationQuietInterval
                                quietSince = alreadyQuiet ? pane.lastActivityAt : now
                            }
                            if let since = quietSince,
                               now.timeIntervalSince(since) >= shellNoIntegrationQuietInterval {
                                return (true, didWait)
                            }
                        } else {
                            lastObservedGeneration = nil
                            quietSince = nil
                        }
                    } else {
                        lastObservedGeneration = nil
                        quietSince = nil
                    }
                }
            }

            let elapsed = now.timeIntervalSince(start)
            if elapsed >= timeout {
                FeishuBridgeLogger.sync.warning(
                    "Shell readiness wait timed out after \(String(format: "%.1f", elapsed), privacy: .public)s for pane \(pane.id.uuidString, privacy: .public); proceeding with launch command"
                )
                return (false, didWait)
            }

            didWait = true
            let remaining = timeout - elapsed
            await sleepForLaunch(min(pollInterval, remaining))
        }
    }

    /// Returns true once the launched agent (or its wrapper) holds the pane's foreground rather than
    /// an idle interactive login shell.
    static func hasLaunchedAgentStarted(in pane: TerminalPane) -> Bool {
        guard !pane.isClosed, pane.exited == nil else { return false }
        if FeishuBridgeSyncEngine.isAgentRunningInForeground(pane) {
            return true
        }
        guard pane.controlMetrics.pid > 0 else { return false }
        return !pane.isForegroundInteractiveShell(live: true)
    }

    func isAwaitingLaunchConfirmation(for paneID: UUID) -> Bool {
        launchConfirmationTasks[paneID] != nil
    }

    func cancelLaunchConfirmation(for paneID: UUID) {
        launchConfirmationGenerations[paneID] = (launchConfirmationGenerations[paneID] ?? 0) &+ 1
        launchConfirmationTasks.removeValue(forKey: paneID)?.cancel()
    }

    func cancelAllLaunchConfirmations() {
        for paneID in Array(launchConfirmationTasks.keys) {
            cancelLaunchConfirmation(for: paneID)
        }
    }

    func waitForLaunchConfirmation(for paneID: UUID) async {
        await launchConfirmationTasks[paneID]?.value
    }

    func startLaunchConfirmationMonitor(for pane: TerminalPane, isScheduledTask: Bool) {
        let paneID = pane.id
        cancelLaunchConfirmation(for: paneID)
        let generation = (launchConfirmationGenerations[paneID] ?? 0) &+ 1
        launchConfirmationGenerations[paneID] = generation

        let task = Task { @MainActor [weak self, weak pane] in
            defer {
                if let self, self.launchConfirmationGenerations[paneID] == generation {
                    self.launchConfirmationTasks.removeValue(forKey: paneID)
                }
            }
            // Yield once so callers (e.g. FeishuScheduleEngine.execute) commit activeRuns before
            // any accelerated-clock check can fire `onScheduledAgentDidNotStart`.
            await Task.yield()
            guard let self, let pane, !Task.isCancelled else { return }

            let startedFirstWindow = await self.waitForAgentStartupWindow(pane: pane)
            guard !Task.isCancelled else { return }
            if startedFirstWindow {
                self.notifyAgentObservedIfConfirmed(pane: pane, isScheduledTask: isScheduledTask)
                return
            }
            guard !pane.isClosed, pane.exited == nil else { return }

            FeishuBridgeLogger.sync.notice(
                "Agent did not start within confirmation window in pane \(paneID.uuidString, privacy: .public); sending retry Enter"
            )
            _ = self.deliverKey(to: pane, keySpec: "enter", userInitiated: false)

            let startedSecondWindow = await self.waitForAgentStartupWindow(pane: pane)
            guard !Task.isCancelled else { return }
            if startedSecondWindow {
                self.notifyAgentObservedIfConfirmed(pane: pane, isScheduledTask: isScheduledTask)
                return
            }
            guard !pane.isClosed, pane.exited == nil else { return }

            if isScheduledTask {
                FeishuBridgeLogger.sync.warning(
                    "Scheduled agent did not start after retry Enter in pane \(paneID.uuidString, privacy: .public); marking run failed"
                )
                if self.launchConfirmationGenerations[paneID] == generation {
                    self.launchConfirmationTasks.removeValue(forKey: paneID)
                }
                await self.env.onScheduledAgentDidNotStart(paneID)
            } else {
                FeishuBridgeLogger.sync.warning(
                    "Launched agent did not start after retry Enter in pane \(paneID.uuidString, privacy: .public)"
                )
            }
        }
        launchConfirmationTasks[paneID] = task
    }

    private func waitForAgentStartupWindow(pane: TerminalPane) async -> Bool {
        let window = max(0, agentLaunchConfirmTimeout)
        let pollInterval = max(0.005, agentLaunchConfirmPollInterval)
        let start = launchClock()
        while true {
            if Task.isCancelled || pane.isClosed || pane.exited != nil {
                return false
            }
            let started = agentStartupCheckProvider?(pane) ?? Self.hasLaunchedAgentStarted(in: pane)
            if started {
                return true
            }
            let elapsed = launchClock().timeIntervalSince(start)
            if elapsed >= window {
                return false
            }
            let remaining = window - elapsed
            await sleepForLaunch(min(pollInterval, remaining))
        }
    }

    private func notifyAgentObservedIfConfirmed(pane: TerminalPane, isScheduledTask: Bool) {
        guard isScheduledTask else { return }
        env.onScheduledAgentObservedRunning(pane.id)
    }

    /// Types `selectedAgent`'s launch command into `targetPane` and binds the pane to a Feishu root:
    /// the card `messageID` patched in place when given, otherwise a new root card posted to
    /// `chatID` (or the default target). Returns nil when the root card cannot be published.
    /// `launchCommandOverride` (a resume command, for one) is typed instead of a new launch.
    /// The caller holds the pane lock.
    func launchAgentAndBindTopic(
        selectedAgent: FeishuLauncherAgent,
        resolvedModel: String?,
        resolvedEffort: String?,
        resolvedFastMode: Bool,
        effectiveLaunchPrompt: String,
        effectivePendingPrompt: String?,
        targetPane: TerminalPane,
        targetSession: WorkspaceModel,
        chatID: String,
        chatType: String,
        requesterOpenID: String,
        messageID: String,
        baselineCleanLines: [String],
        desiredTabLabel: String?,
        launchCommandOverride: String? = nil,
        launchTimeZoneID: String? = nil,
        receiveIDOverride: String? = nil,
        receiveIDTypeOverride: FeishuReceiveIDType? = nil,
        layoutOverride: FeishuSessionLayout? = nil,
        topicTitleOverride: String? = nil,
        scheduledTaskID: String? = nil
    ) async -> LaunchedTopic? {
        let launchedCmd = launchCommandOverride ?? prepareLaunchCommand(
            for: selectedAgent,
            model: resolvedModel,
            effort: resolvedEffort,
            fastMode: resolvedFastMode,
            initialPrompt: effectiveLaunchPrompt,
            timeZoneID: launchTimeZoneID
        )
        let readiness = await waitForShellReadyDetailed(for: targetPane)
        let effectiveBaselineCleanLines = readiness.didWait
            ? syncEngine.captureCleanedTerminalLines(from: targetPane)
            : baselineCleanLines
        deliverText(to: targetPane, text: launchedCmd, submit: true, userInitiated: scheduledTaskID == nil)

        let prefs = env.preferences()
        let agentName = selectedAgent.displayName
        let tab = targetSession.tabs.first { $0.paneIDs.contains(targetPane.id) }
        let tabTitle = tab?.label ?? (targetPane.title.isEmpty ? targetSession.workspaceName : targetPane.title)
        let workspaceName = targetSession.workspaceName
        let displayPath = targetPane.displayPath.isEmpty ? targetPane.cwd : targetPane.displayPath
        let blockID = "block:" + targetPane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let initialState: FeishuAgentActivityState = .working
        let normalizedTopicTitle: String? = {
            guard let topicTitleOverride else { return nil }
            let truncated = FeishuStreamingCardBuilder.truncatedTopicTitle(topicTitleOverride)
            return truncated.isEmpty ? nil : truncated
        }()

        let resolvedChatType: String
        if !chatType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedChatType = chatType
        } else {
            resolvedChatType = syncEngine.isGroupConversation(chatType: nil, chatID: chatID) ? "group" : "p2p"
        }
        let launchLayout = layoutOverride ?? syncEngine.sessionLayout(forChatType: resolvedChatType, chatID: chatID)
        let webOpts = syncEngine.webTerminalCardOptions(
            for: targetPane.id,
            chatType: resolvedChatType,
            chatID: chatID.isEmpty ? nil : chatID
        )

        let mentionID = authPolicy.resolvedMentionOpenID(
            preferred: requesterOpenID,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )

        let isGroupLaunch = syncEngine.isGroupConversation(chatType: resolvedChatType, chatID: chatID)
        if isGroupLaunch, env.hasGroupAllMessageScope() == nil, !chatID.isEmpty,
           let granted = await messaging.probeGroupAllMessageScope(chatID: chatID, preferences: prefs) {
            env.setHasGroupAllMessageScope(granted)
        }
        let requiresMention = await syncEngine.groupRequiresBotMention(isGroup: isGroupLaunch, chatID: chatID)

        let rootCardObject = FeishuStreamingCardBuilder.buildTopicRootCardObject(
            agentName: agentName,
            tabTitle: tabTitle,
            workspaceName: workspaceName,
            displayPath: displayPath,
            activityState: initialState,
            blockID: blockID,
            allowInboundControl: allowInbound,
            webTerminalURL: webOpts.url,
            enableWebTerminalCallback: webOpts.enableCallback,
            enableShareToGroupCallback: allowInbound,
            requiresGroupBotMention: requiresMention,
            botMentionName: env.botDisplayName(),
            mentionScopeMissing: syncEngine.groupMentionScopeMissing,
            layout: launchLayout,
            customTitle: normalizedTopicTitle
        )

        let rootID: String
        if !messageID.isEmpty {
            rootID = messageID
            do {
                let rootData = try JSONSerialization.data(withJSONObject: rootCardObject, options: [.withoutEscapingSlashes])
                try await messaging.patchCard(messageID: rootID, cardData: rootData, preferences: prefs)
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to patch launched topic root card \(rootID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        } else {
            do {
                let rootData = try JSONSerialization.data(withJSONObject: rootCardObject, options: [.withoutEscapingSlashes])
                let effectiveReceiveID: String?
                let effectiveReceiveType: String?
                if let explicitID = receiveIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !explicitID.isEmpty {
                    effectiveReceiveID = explicitID
                    if let explicitType = receiveIDTypeOverride {
                        effectiveReceiveType = explicitType.rawValue
                    } else if explicitID.hasPrefix("ou_") {
                        effectiveReceiveType = FeishuReceiveIDType.openID.rawValue
                    } else {
                        effectiveReceiveType = FeishuReceiveIDType.chatID.rawValue
                    }
                } else if !chatID.isEmpty {
                    effectiveReceiveID = chatID
                    effectiveReceiveType = FeishuReceiveIDType.chatID.rawValue
                } else {
                    effectiveReceiveID = nil
                    effectiveReceiveType = nil
                }
                rootID = try await messaging.postCard(
                    cardData: rootData,
                    preferences: prefs,
                    receiveIDOverride: effectiveReceiveID,
                    receiveIDTypeOverride: effectiveReceiveType
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to post launched topic root card: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        var buffer = FeishuTerminalStreamBuffer()
        buffer.resetForNewTurn(currentCleanLines: effectiveBaselineCleanLines, freshCardID: nil)
        let initialSegTerminalText = ""

        let observedAtLaunch = FeishuBridgeSyncEngine.isAgentRunningInForeground(targetPane)
        var binding = FeishuTopicBinding(
            paneID: targetPane.id,
            blockID: blockID,
            rootMessageID: rootID,
            streamingMessageID: rootID,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            agentName: agentName,
            displayPath: displayPath,
            activityState: initialState,
            lastSignature: "",
            lastUpdatedAt: Date(),
            pendingTurnPrompt: effectivePendingPrompt,
            pendingTurnSentAt: Date(),
            chatID: chatID.isEmpty ? nil : chatID,
            chatType: resolvedChatType,
            turnLaunchCommand: launchedCmd,
            notifyOpenID: mentionID,
            pendingCompletionNotifyOpenID: effectivePendingPrompt != nil ? mentionID : nil,
            pendingTurnStartedAt: effectivePendingPrompt != nil ? Date() : nil,
            hasObservedTurnWorkingOrOutput: false,
            hasObservedForegroundAgent: observedAtLaunch ? true : nil,
            launchedFromShellAt: Date(),
            autoAssignedPaneLabel: desiredTabLabel,
            scheduledTaskID: scheduledTaskID,
            customTopicTitle: normalizedTopicTitle
        )
        binding.recordRootThread(
            messageID: rootID,
            chatID: chatID.isEmpty ? nil : chatID,
            chatType: resolvedChatType,
            layout: launchLayout
        )
        targetPane.restoredAgentKind = selectedAgent.agent.rawValue
        syncEngine.recordGroupBindingLastAgent(selectedAgent.displayName, forPane: targetPane.id)
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].lastTurnOutputAt = nil
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].lastObservedTurnText = ""
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].observedOSCWorking = false
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].didSplitAfterProactiveSendInCurrentTurn = false
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].lastCompletedTailCardID = nil
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].scheduledIdleSettleGeneration =
            (topicStore.paneStates[targetPane.id]?.scheduledIdleSettleGeneration ?? 0) &+ 1

        if let seg1Data = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            activityState: initialState,
            terminalText: initialSegTerminalText,
            segmentIndex: 1,
            isSealed: false,
            pendingPrompt: effectivePendingPrompt,
            blockID: blockID,
            allowInboundControl: allowInbound,
            mentionOpenID: nil,
            displayOptions: prefs.outputDisplayOptions
        ),
        let replyID = await syncEngine.sendSessionCardWithRetry(for: binding, cardData: seg1Data) {
            let sig = FeishuTopicStore.segmentPayloadSignature(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: initialState,
                terminalText: initialSegTerminalText,
                segmentIndex: 1,
                isSealed: false,
                pendingPrompt: effectivePendingPrompt,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil
            )
            buffer.segmentCardIDs = [replyID]
            buffer.recordSentPayload(sig, forCardID: replyID, isSealed: false)
            binding.appendHistoricalCardID(replyID)
            binding.streamingMessageID = replyID
            topicStore.applyBindingTailState(
                binding: &binding,
                paneID: targetPane.id,
                rawSignature: sig,
                segmentIndex: 1,
                pendingPrompt: effectivePendingPrompt,
                mentionOpenID: nil,
                terminalText: initialSegTerminalText
            )
        }

        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].streamBuffer = buffer
        topicStore.paneStates[targetPane.id, default: FeishuPaneState()].lastPatchTime = Date()
        topicStore.paneStates[targetPane.id]?.lastSyncedSnapshot = nil
        topicStore.paneStates[targetPane.id]?.isAwaitingResumeSelection = false
        topicStore.paneStates[targetPane.id]?.resumeSettleUntil = nil
        topicStore.setBinding(binding, for: targetPane.id)
        syncEngine.ensureTickTimer()
        topicStore.persistBindings(immediate: true)
        scheduleDelayedSync(for: targetPane.id)
        startLaunchConfirmationMonitor(for: targetPane, isScheduledTask: scheduledTaskID != nil)
        return LaunchedTopic(
            binding: binding,
            rootCardObject: rootCardObject,
            agentName: agentName,
            workspaceName: workspaceName
        )
    }

    // MARK: - Prompt & Terminal Input Delivery

    /// Types a prompt from Feishu into the pane's agent. Returns false when the pane stayed busy
    /// with another operation for `inboundPaneLockTimeout`, so the caller can say it was not sent;
    /// every other outcome reports itself.
    @discardableResult
    func deliverPromptToBoundTopic(
        prompt: String,
        binding: FeishuTopicBinding,
        pane: TerminalPane,
        in model: WorkspaceModel,
        senderOpenID: String? = nil,
        replyRootMessageID: String? = nil,
        replyChatID: String? = nil,
        replyChatType: String? = nil,
        sourceMessageID: String? = nil
    ) async -> Bool {
        guard await topicStore.waitForPaneIdleAndLock(pane.id, timeout: topicStore.inboundPaneLockTimeout) else {
            return false
        }
        defer { topicStore.unlockPane(pane.id) }

        let storedRootMessageID = topicStore.binding(for: pane.id)?.rootMessageID ?? binding.rootMessageID
        let prefs = env.preferences()
        var activeBinding = resolveActiveBindingForInboundReply(
            binding: binding,
            paneID: pane.id,
            replyRootMessageID: replyRootMessageID,
            replyChatID: replyChatID,
            replyChatType: replyChatType
        )
        let turnMentionID = authPolicy.resolvedMentionOpenID(
            preferred: senderOpenID ?? activeBinding.notifyOpenID,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: activeBinding.agentName)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let isResumeCommand = FeishuTerminalOutputSegmenter.isSlashResumeCommand(prompt)
        let isClearCommand = FeishuTerminalOutputSegmenter.isSlashClearCommand(prompt)
        let hadActiveSegmentCardBeforeRead = !(topicStore.paneStates[pane.id]?.streamBuffer?.segmentCardIDs.isEmpty ?? true)
        let captured = syncEngine.captureCleanedTerminalLinesWithClearCut(
            from: pane,
            applySuppressionLift: !isClearCommand && !isResumeCommand
        )
        let currentCleanLines = captured.lines
        topicStore.paneStates[pane.id]?.lastSyncedSnapshot = nil

        // If an unowned desktop turn (no active segment card) landed on the cleared transcript
        // before the periodic sync tick ran, flush each desktop segment as its own sealed card
        // before posting the new Feishu turn's working card. If an active working card already
        // owns that turn (consecutive Feishu prompts), leave it to `sealActiveSegmentCardIfNeeded`
        // so it is sealed into its existing card with zero duplication. If any segment fails to
        // send, enqueue ONLY the unsent segment payload(s) for independent retry on the next sync
        // so already-sent segments never duplicate and failed segments never bleed into T6's card.
        if !isResumeCommand, !isClearCommand,
           !hadActiveSegmentCardBeforeRead,
           let cut = captured.sameSessionClearedPrefixCut,
           cut < currentCleanLines.count {
            let desktopTurnLines = Array(currentCleanLines[cut...])
            let desktopSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                lines: desktopTurnLines,
                displayOptions: prefs.outputDisplayOptions
            )
            var sendFailed = false
            for (offset, seg) in desktopSegments.enumerated() {
                let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                guard let cardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                    agentName: agentName,
                    tabTitle: tabTitle,
                    displayPath: displayPath,
                    activityState: .done,
                    terminalText: seg.text,
                    segmentIndex: offset + 1,
                    isSealed: true,
                    pendingPrompt: nil,
                    blockID: blockID,
                    allowInboundControl: allowInbound,
                    mentionOpenID: nil,
                    preclassifiedVisibleItems: seg.visibleItems,
                    displayOptions: prefs.outputDisplayOptions
                ) else { continue }
                if !sendFailed,
                   let sentID = await syncEngine.sendSessionCardWithRetry(for: activeBinding, cardData: cardData) {
                    if var currentBinding = topicStore.binding(for: pane.id),
                       currentBinding.rootMessageID == storedRootMessageID {
                        currentBinding.appendHistoricalCardID(sentID)
                        currentBinding.streamingMessageID = sentID
                        topicStore.setBinding(currentBinding, for: pane.id)
                        activeBinding.appendHistoricalCardID(sentID)
                        activeBinding.streamingMessageID = sentID
                    }
                } else {
                    sendFailed = true
                    if topicStore.binding(for: pane.id)?.rootMessageID == storedRootMessageID {
                        topicStore.paneStates[pane.id, default: FeishuPaneState()]
                            .pendingUnsyncedDesktopCards.append((cardData: cardData, targetBinding: activeBinding))
                    }
                }
            }
        }

        if !isResumeCommand, !isClearCommand, activeBinding.activityState != .working {
            var workingRootSnapshot = activeBinding
            workingRootSnapshot.workspaceName = model.workspaceName
            workingRootSnapshot.tabTitle = tabTitle
            workingRootSnapshot.agentName = agentName
            workingRootSnapshot.displayPath = displayPath
            workingRootSnapshot.activityState = .working
            await syncEngine.patchAllTopicRootCards(for: workingRootSnapshot, activityState: .working)
        }

        await sealActiveSegmentCardIfNeeded(
            pane: pane,
            activeBinding: activeBinding,
            currentCleanLines: currentCleanLines,
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            blockID: blockID,
            allowInbound: allowInbound,
            prefs: prefs
        )

        // The caller checked the agent before waiting for the pane and posting cards; it may have
        // exited since (`/exit` followed by another message), and its shell must not get the text.
        guard paneStillRunsAgent(pane, binding: activeBinding) else {
            await reportPromptNotDelivered(binding: activeBinding)
            return true
        }

        // If the terminal is waiting on an interactive Q&A picker (Cursor AskQuestion, Claude
        // AskUserQuestion, Codex/TRAE request_user_input, Antigravity ask_question), translate
        // plain-text Feishu thread replies ("1", "1,3", "跳过", or custom answer) into exact picker
        // keystrokes instead of dumping raw text into the form.
        if !isResumeCommand, !isClearCommand {
            let liveScreen = syncEngine.terminalCaptureProvider?(pane) ?? pane.capture()
            let agentHint = CodingAgent.detect(programName: pane.programName)
            if let liveQuestion = AgentInteractiveQuestionParser.parseScreen(liveScreen, agentHint: agentHint) {
                let intent = CursorAskQuestionParser.parseTextReply(prompt, for: liveQuestion)
                let actions: [CursorPickerAction]
                switch intent {
                case .skip:
                    actions = AgentInteractiveQuestionParser.keyActions(
                        for: liveQuestion,
                        selectedIndices: [],
                        customText: nil,
                        skip: true
                    )
                case .pick(let indices):
                    actions = AgentInteractiveQuestionParser.keyActions(
                        for: liveQuestion,
                        selectedIndices: indices,
                        customText: nil
                    )
                case .custom(let customText):
                    actions = AgentInteractiveQuestionParser.keyActions(
                        for: liveQuestion,
                        selectedIndices: [],
                        customText: customText
                    )
                }
                if !actions.isEmpty {
                    await executeCursorPickerActions(actions, on: pane, pickerKind: liveQuestion.pickerKind)
                    scheduleDelayedSync(for: pane.id)
                    return true
                }
            }
        }

        await deliverPreparedPromptLocked(
            prompt: prompt,
            activeBinding: activeBinding,
            storedRootMessageID: storedRootMessageID,
            pane: pane,
            in: model,
            turnMentionID: turnMentionID,
            agentName: agentName,
            tab: tab,
            tabTitle: tabTitle,
            displayPath: displayPath,
            blockID: blockID,
            allowInbound: allowInbound,
            prefs: prefs,
            currentCleanLines: currentCleanLines,
            sourceMessageID: sourceMessageID
        )
        return true
    }

    /// Sends a single `Esc` key to interrupt the active agent turn in `pane`. When `followUpPrompt`
    /// is provided (`/esc <new instruction>`), waits briefly for the agent to settle out of
    /// `.working`/`.blocked` (bounded by `interruptFollowUpSettleTimeout`) under the same pane lock,
    /// then delivers the follow-up instruction as a fresh turn.
    @discardableResult
    func deliverInterruptToBoundTopic(
        followUpPrompt: String?,
        binding: FeishuTopicBinding,
        pane: TerminalPane,
        in model: WorkspaceModel,
        senderOpenID: String? = nil,
        replyRootMessageID: String? = nil,
        replyChatID: String? = nil,
        replyChatType: String? = nil,
        sourceMessageID: String? = nil
    ) async -> Bool {
        guard await topicStore.waitForPaneIdleAndLock(pane.id, timeout: topicStore.inboundPaneLockTimeout) else {
            return false
        }
        defer { topicStore.unlockPane(pane.id) }

        let storedRootMessageID = topicStore.binding(for: pane.id)?.rootMessageID ?? binding.rootMessageID
        let prefs = env.preferences()
        let activeBinding = resolveActiveBindingForInboundReply(
            binding: binding,
            paneID: pane.id,
            replyRootMessageID: replyRootMessageID,
            replyChatID: replyChatID,
            replyChatType: replyChatType
        )
        let turnMentionID = authPolicy.resolvedMentionOpenID(
            preferred: senderOpenID ?? activeBinding.notifyOpenID,
            preferences: prefs,
            botOpenID: env.botOpenID()
        )
        let agentName = FeishuBridgeSyncEngine.resolveAgentDisplayName(for: pane, preserving: activeBinding.agentName)
        let tab = model.tabs.first { $0.paneIDs.contains(pane.id) }
        let tabTitle = tab?.label ?? (pane.title.isEmpty ? model.workspaceName : pane.title)
        let displayPath = pane.displayPath.isEmpty ? pane.cwd : pane.displayPath
        let blockID = "block:" + pane.id.uuidString.lowercased()
        let allowInbound = prefs.allowInboundControl
        let currentCleanLines = syncEngine.captureCleanedTerminalLines(from: pane)
        topicStore.paneStates[pane.id]?.lastSyncedSnapshot = nil

        await sealActiveSegmentCardIfNeeded(
            pane: pane,
            activeBinding: activeBinding,
            currentCleanLines: currentCleanLines,
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            blockID: blockID,
            allowInbound: allowInbound,
            prefs: prefs
        )

        guard paneStillRunsAgent(pane, binding: activeBinding) else {
            await reportPromptNotDelivered(binding: activeBinding)
            return true
        }

        syncEngine.clearTurnAcknowledgement(for: pane.id)
        syncEngine.notifyPaneStateCleared(for: pane.id)
        topicStore.paneStates[pane.id]?.hookTurnEndedAt = nil
        _ = deliverKey(to: pane, keySpec: "esc")

        let trimmedFollowUp = followUpPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedFollowUp.isEmpty {
            if activeBinding.activityState != .idle {
                var idleRootSnapshot = activeBinding
                idleRootSnapshot.workspaceName = model.workspaceName
                idleRootSnapshot.tabTitle = tabTitle
                idleRootSnapshot.agentName = agentName
                idleRootSnapshot.displayPath = displayPath
                idleRootSnapshot.activityState = .idle
                await syncEngine.patchAllTopicRootCards(for: idleRootSnapshot, activityState: .idle)
            }

            let confirmText = "› /esc\n\(L("Interrupt (Esc) sent to terminal. Send your next message to continue."))"
            var confirmReplyID: String?
            if let confirmCardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: .idle,
                terminalText: confirmText,
                segmentIndex: 1,
                isSealed: true,
                pendingPrompt: nil,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil,
                displayOptions: prefs.outputDisplayOptions
            ) {
                confirmReplyID = await syncEngine.sendSessionCardWithRetry(
                    for: activeBinding,
                    cardData: confirmCardData
                )
            }

            var nextBuffer = topicStore.paneStates[pane.id]?.streamBuffer ?? FeishuTerminalStreamBuffer()
            nextBuffer.rebaselineToCurrentHistory(cleanLines: currentCleanLines)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = nextBuffer
            topicStore.recordExitCacheText("", for: pane.id)
            topicStore.paneStates[pane.id]?.lastTurnOutputAt = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = ""
            topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = false
            topicStore.paneStates[pane.id, default: FeishuPaneState()].scheduledIdleSettleGeneration =
                (topicStore.paneStates[pane.id]?.scheduledIdleSettleGeneration ?? 0) &+ 1

            var updated = activeBinding
            if let confirmReplyID {
                updated.streamingMessageID = confirmReplyID
                updated.appendHistoricalCardID(confirmReplyID)
            }
            updated.workspaceName = model.workspaceName
            updated.tabTitle = tabTitle
            updated.agentName = agentName
            updated.displayPath = displayPath
            updated.pendingTurnPrompt = nil
            updated.pendingTurnSentAt = nil
            updated.turnLaunchCommand = nil
            updated.notifyOpenID = turnMentionID
            updated.pendingCompletionNotifyOpenID = nil
            updated.pendingCompletionIsLocalTurn = nil
            updated.pendingTurnStartedAt = nil
            updated.hasObservedTurnWorkingOrOutput = nil
            updated.lastSegmentIndex = 1
            updated.lastPendingPrompt = nil
            updated.lastMentionOpenID = nil
            updated.activityState = .idle
            updated.lastUpdatedAt = Date()
            topicStore.setBinding(updated, for: pane.id)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
            topicStore.persistBindings(immediate: true)
            scheduleDelayedSync(for: pane.id)
            return true
        }

        // `/esc <new instruction>`: give the TUI a brief window to abort the interrupted turn before typing.
        await waitForInterruptSettle(for: pane)
        guard !pane.isClosed, paneStillRunsAgent(pane, binding: activeBinding) else {
            await reportPromptNotDelivered(binding: activeBinding)
            return true
        }

        let postInterruptCleanLines = syncEngine.captureCleanedTerminalLines(from: pane)
        let isResumeCommand = FeishuTerminalOutputSegmenter.isSlashResumeCommand(trimmedFollowUp)
        let isClearCommand = FeishuTerminalOutputSegmenter.isSlashClearCommand(trimmedFollowUp)
        if !isResumeCommand, !isClearCommand, activeBinding.activityState != .working {
            var workingRootSnapshot = activeBinding
            workingRootSnapshot.workspaceName = model.workspaceName
            workingRootSnapshot.tabTitle = tabTitle
            workingRootSnapshot.agentName = agentName
            workingRootSnapshot.displayPath = displayPath
            workingRootSnapshot.activityState = .working
            await syncEngine.patchAllTopicRootCards(for: workingRootSnapshot, activityState: .working)
        }

        await deliverPreparedPromptLocked(
            prompt: trimmedFollowUp,
            activeBinding: activeBinding,
            storedRootMessageID: storedRootMessageID,
            pane: pane,
            in: model,
            turnMentionID: turnMentionID,
            agentName: agentName,
            tab: tab,
            tabTitle: tabTitle,
            displayPath: displayPath,
            blockID: blockID,
            allowInbound: allowInbound,
            prefs: prefs,
            currentCleanLines: postInterruptCleanLines,
            sourceMessageID: sourceMessageID
        )
        return true
    }

    private func waitForInterruptSettle(for pane: TerminalPane) async {
        let minDelay = max(0, interruptFollowUpMinDelay)
        let timeout = max(minDelay, interruptFollowUpSettleTimeout)
        let pollInterval = max(0.01, interruptFollowUpPollInterval)
        let start = Date()
        if minDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(minDelay * 1_000_000_000))
        }
        guard interruptFollowUpSettleTimeout > 0 else { return }
        let deadline = start.addingTimeInterval(timeout)
        while Date() < deadline {
            if pane.isClosed || pane.exited != nil { return }
            let oscState = FeishuBridgeSyncEngine.resolveActivityStatus(from: pane)
            if oscState != .working && oscState != .blocked {
                let rawActivityLines = syncEngine.captureTerminalLinesForSync(from: pane).rawActivityLines
                let screen = FeishuViewportExtractor.classifyActivity(from: rawActivityLines)
                if !screen.isLikelyWorking && !screen.hasInteractivePrompt {
                    return
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return }
            let step = min(pollInterval, remaining)
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
        }
    }

    private func resolveActiveBindingForInboundReply(
        binding: FeishuTopicBinding,
        paneID: UUID,
        replyRootMessageID: String?,
        replyChatID: String?,
        replyChatType: String?
    ) -> FeishuTopicBinding {
        var activeBinding = topicStore.binding(for: paneID) ?? binding
        if let incomingRoot = replyRootMessageID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingRoot.isEmpty,
           incomingRoot != activeBinding.rootMessageID,
           activeBinding.isKnownRootMessageID(incomingRoot) {
            activeBinding.rootMessageID = incomingRoot
            if let incomingChat = replyChatID, !incomingChat.isEmpty {
                activeBinding.chatID = incomingChat
            } else if let knownChat = activeBinding.rootChatsByMessageID?[incomingRoot] {
                activeBinding.chatID = knownChat
            }
            if let incomingType = replyChatType, !incomingType.isEmpty {
                activeBinding.chatType = incomingType
            } else if let knownType = activeBinding.rootChatTypesByMessageID?[incomingRoot] {
                activeBinding.chatType = knownType
            }
        }
        return activeBinding
    }

    func sealActiveSegmentCardIfNeeded(
        pane: TerminalPane,
        activeBinding: FeishuTopicBinding,
        currentCleanLines: [String],
        agentName: String,
        tabTitle: String,
        displayPath: String,
        blockID: String,
        allowInbound: Bool,
        prefs: FeishuBridgePreferences
    ) async {
        // Seal the previous active segment card if it already rendered turn output.
        guard var previousBuffer = topicStore.paneStates[pane.id]?.streamBuffer,
              let previousCardID = previousBuffer.segmentCardIDs.last,
              previousCardID != activeBinding.rootMessageID,
              !previousBuffer.sealedCardIDs.contains(previousCardID) else {
            return
        }
        let preIngestCardCount = previousBuffer.segmentCardIDs.count
        let preIngestCompactedCount = previousBuffer.compactedSegmentCount
        let preIngestParsed = previousBuffer.lastSentPayloadByCardID[previousCardID]
            .flatMap(FeishuTopicStore.parseSegmentPayloadSignature)
        let finalDelta = previousBuffer.ingest(cleanLines: currentCleanLines)
        let usePreIngestSnapshot = previousBuffer.didResetOnLastIngest || previousBuffer.segmentCardIDs.isEmpty
        let finalSegments: [FeishuClassifiedSegment]
        if usePreIngestSnapshot {
            finalSegments = []
        } else {
            finalSegments = FeishuOutputClassifier.segmentClassifiedForFeishuCards(
                lines: finalDelta,
                displayOptions: prefs.outputDisplayOptions
            )
        }
        let fallbackText = preIngestParsed?.terminalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (preIngestParsed?.terminalText ?? "")
            : (activeBinding.pendingTurnPrompt.map { "› \($0)" } ?? "")
        let rawTailSegment: FeishuClassifiedSegment?
        if finalSegments.isEmpty {
            rawTailSegment = nil
        } else {
            let activeCount = usePreIngestSnapshot ? preIngestCardCount : previousBuffer.segmentCardIDs.count
            let targetIdx = min(max(0, activeCount - 1), finalSegments.count - 1)
            rawTailSegment = finalSegments[targetIdx]
        }
        let rawTail = rawTailSegment?.text ?? ""
        let sealedTerminalText = rawTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fallbackText
            : rawTail

        guard !sealedTerminalText.isEmpty else { return }
        let segCount = usePreIngestSnapshot
            ? (preIngestCompactedCount + max(1, preIngestCardCount))
            : (previousBuffer.compactedSegmentCount + max(1, previousBuffer.segmentCardIDs.count))
        let hasSubstantiveSealedContent = !rawTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (preIngestParsed?.terminalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let previousCardMention = previousBuffer.lastSentPayloadByCardID[previousCardID]
            .flatMap { FeishuTopicStore.parseSegmentPayloadSignature($0)?.mentionOpenID }
            ?? preIngestParsed?.mentionOpenID
            ?? (previousCardID == activeBinding.streamingMessageID ? activeBinding.lastMentionOpenID : nil)
            ?? (hasSubstantiveSealedContent ? activeBinding.pendingCompletionNotifyOpenID : nil)
        do {
            let sealedData = try FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: .done,
                terminalText: sealedTerminalText,
                segmentIndex: segCount,
                isSealed: true,
                pendingPrompt: nil,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: previousCardMention,
                preclassifiedVisibleItems: rawTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawTailSegment?.visibleItems,
                displayOptions: prefs.outputDisplayOptions
            )
            do {
                try await messaging.patchCard(
                    messageID: previousCardID,
                    cardData: sealedData,
                    preferences: prefs
                )
            } catch {
                FeishuBridgeLogger.sync.warning("Failed to seal previous segment card \(previousCardID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            previousBuffer.sealCard(previousCardID)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = previousBuffer
        } catch {
            FeishuBridgeLogger.sync.warning("Failed to build sealed segment card for pane \(pane.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func deliverPreparedPromptLocked(
        prompt: String,
        activeBinding: FeishuTopicBinding,
        storedRootMessageID: String,
        pane: TerminalPane,
        in model: WorkspaceModel,
        turnMentionID: String?,
        agentName: String,
        tab: WorkspaceTab?,
        tabTitle: String,
        displayPath: String,
        blockID: String,
        allowInbound: Bool,
        prefs: FeishuBridgePreferences,
        currentCleanLines: [String],
        sourceMessageID: String?
    ) async {
        let isResumeCommand = FeishuTerminalOutputSegmenter.isSlashResumeCommand(prompt)
        let isClearCommand = FeishuTerminalOutputSegmenter.isSlashClearCommand(prompt)

        if isResumeCommand {
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            deliverText(to: pane, text: prompt, submit: true)

            if activeBinding.activityState != .idle {
                var idleRootSnapshot = activeBinding
                idleRootSnapshot.workspaceName = model.workspaceName
                idleRootSnapshot.tabTitle = tabTitle
                idleRootSnapshot.agentName = agentName
                idleRootSnapshot.displayPath = displayPath
                idleRootSnapshot.activityState = .idle
                await syncEngine.patchAllTopicRootCards(for: idleRootSnapshot, activityState: .idle)
            }

            let confirmText = "› \(trimmedPrompt)\n\(L("Resume command sent to terminal. Historical messages are skipped; only new messages after resuming will sync here."))"
            var confirmReplyID: String?
            if let confirmCardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: .idle,
                terminalText: confirmText,
                segmentIndex: 1,
                isSealed: true,
                pendingPrompt: nil,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil,
                displayOptions: prefs.outputDisplayOptions
            ) {
                confirmReplyID = await syncEngine.sendSessionCardWithRetry(
                    for: activeBinding,
                    cardData: confirmCardData
                )
            }

            // Guard against the user unbinding this topic/group while confirmation HTTP was in flight.
            // Compare against `storedRootMessageID` (not `activeBinding.rootMessageID`, which may
            // point at a secondary shared-topic root such as the original DM thread).
            guard var updated = topicStore.binding(for: pane.id),
                  updated.rootMessageID == storedRootMessageID else {
                return
            }
            var nextBuffer = topicStore.paneStates[pane.id]?.streamBuffer ?? FeishuTerminalStreamBuffer()
            nextBuffer.rebaselineToCurrentHistory(cleanLines: currentCleanLines)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = nextBuffer
            topicStore.recordExitCacheText("", for: pane.id)
            topicStore.clearTrackedTranscriptLocation(for: pane.id)
            syncEngine.sessionLocationProbeCache.clear()
            AgentRegistry.invalidateSessionLocationCaches(pid: pane.controlMetrics.pid, foregroundGroup: pane.foregroundGroup)

            let parts = trimmedPrompt.split(whereSeparator: { $0.isWhitespace })
            let resumeNow = Date()
            topicStore.paneStates[pane.id, default: FeishuPaneState()].clearedSessionSuppression = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].recentlyClearedSessionKeys.removeAll()
            topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingUnsyncedDesktopCards.removeAll()
            topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingPostClearTurnOutput = false
            topicStore.paneStates[pane.id, default: FeishuPaneState()].hasObservedPostClearContentOutput = false
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastTrackAStream = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].latestUsage = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastCompletedTurnElapsedSeconds = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].hookTurnEndedAt = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].isAwaitingResumeSelection = (parts.count <= 1)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].revivedAt = resumeNow
            topicStore.paneStates[pane.id, default: FeishuPaneState()].awaitingRevivedTrackABaseline = true
            topicStore.paneStates[pane.id, default: FeishuPaneState()].pendingRevivedTrackATransition = false
            topicStore.paneStates[pane.id, default: FeishuPaneState()].resumeSettleUntil = resumeNow.addingTimeInterval(3.0)
            topicStore.paneStates[pane.id]?.lastTurnOutputAt = nil
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = ""
            topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = false
            topicStore.paneStates[pane.id, default: FeishuPaneState()].scheduledIdleSettleGeneration =
                (topicStore.paneStates[pane.id]?.scheduledIdleSettleGeneration ?? 0) &+ 1

            if let confirmReplyID {
                updated.streamingMessageID = confirmReplyID
                updated.appendHistoricalCardID(confirmReplyID)
            }
            updated.workspaceName = model.workspaceName
            updated.tabTitle = tabTitle
            updated.agentName = agentName
            updated.displayPath = displayPath
            updated.pendingTurnPrompt = nil
            updated.pendingTurnSentAt = nil
            updated.turnLaunchCommand = nil
            updated.notifyOpenID = turnMentionID
            updated.pendingCompletionNotifyOpenID = nil
            updated.pendingCompletionIsLocalTurn = nil
            updated.pendingTurnStartedAt = nil
            updated.hasObservedTurnWorkingOrOutput = nil
            updated.lastSegmentIndex = 1
            updated.lastPendingPrompt = nil
            updated.lastMentionOpenID = nil
            updated.activityState = .idle
            updated.lastUpdatedAt = Date()
            topicStore.setBinding(updated, for: pane.id)
            topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
            topicStore.persistBindings(immediate: true)
            scheduleDelayedSync(for: pane.id)
            return
        }

        if isClearCommand {
            let previousSession = await capturePreviousSessionMetadata(
                for: pane,
                in: model,
                binding: activeBinding,
                tabLabel: tab?.label,
                tabTitle: tabTitle,
                agentName: agentName
            )
            // Re-verify the stored binding STILL exists with the same primary root after awaiting
            // metadata resolution so an unbind during metadata lookup never resurrects the topic
            // or delivers `/clear` to an unbound pane.
            guard let storedPreClearBinding = topicStore.binding(for: pane.id),
                  storedPreClearBinding.rootMessageID == storedRootMessageID else {
                return
            }
            guard paneStillRunsAgent(pane, binding: storedPreClearBinding) else {
                await reportPromptNotDelivered(binding: activeBinding)
                return
            }

            cancelPendingLocalClear(for: pane.id)
            let preClearScreenLines = syncEngine.captureScreenOnlyCleanLines(from: pane)

            await completeSessionClearLocked(
                command: prompt,
                origin: .feishuInbound,
                activeBinding: activeBinding,
                storedPreClearBinding: storedPreClearBinding,
                pane: pane,
                in: model,
                turnMentionID: turnMentionID,
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                previousSession: previousSession,
                newSessionID: nil,
                baselineCleanLines: preClearScreenLines,
                deliverCommand: {
                    self.deliverText(to: pane, text: prompt, submit: true)
                }
            )
            return
        }

        cancelPendingLocalClear(for: pane.id)
        topicStore.paneStates[pane.id, default: FeishuPaneState()].hasObservedActivitySinceLastClear = true
        deliverText(to: pane, text: prompt, submit: true)
        syncEngine.acknowledgeTurnPrompt(sourceMessageID: sourceMessageID, paneID: pane.id)
        topicStore.paneStates[pane.id]?.hookTurnEndedAt = nil

        let freshCardData = try? FeishuStreamingCardBuilder.buildTerminalSegmentCardData(
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            activityState: .working,
            terminalText: "",
            segmentIndex: 1,
            isSealed: false,
            pendingPrompt: prompt,
            blockID: blockID,
            allowInboundControl: allowInbound,
            mentionOpenID: nil,
            displayOptions: prefs.outputDisplayOptions
        )
        var newReplyID: String?
        if let freshCardData {
            newReplyID = await syncEngine.sendSessionCardWithRetry(
                for: activeBinding,
                cardData: freshCardData
            )
        }

        topicStore.paneStates[pane.id]?.isAwaitingResumeSelection = false
        topicStore.paneStates[pane.id]?.resumeSettleUntil = nil
        topicStore.paneStates[pane.id]?.didSplitAfterProactiveSendInCurrentTurn = false
        topicStore.paneStates[pane.id]?.lastCompletedTailCardID = nil
        var nextBuffer = topicStore.paneStates[pane.id]?.streamBuffer ?? FeishuTerminalStreamBuffer()
        nextBuffer.resetForNewTurn(currentCleanLines: currentCleanLines, freshCardID: newReplyID)
        var freshCardSig: String?
        if let newReplyID {
            let sig = FeishuTopicStore.segmentPayloadSignature(
                agentName: agentName,
                tabTitle: tabTitle,
                displayPath: displayPath,
                activityState: .working,
                terminalText: "",
                segmentIndex: 1,
                isSealed: false,
                pendingPrompt: prompt,
                blockID: blockID,
                allowInboundControl: allowInbound,
                mentionOpenID: nil
            )
            freshCardSig = sig
            nextBuffer.recordSentPayload(sig, forCardID: newReplyID, isSealed: false)
        }
        topicStore.paneStates[pane.id, default: FeishuPaneState()].streamBuffer = nextBuffer
        topicStore.paneStates[pane.id]?.lastTurnOutputAt = nil
        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastObservedTurnText = ""
        topicStore.paneStates[pane.id, default: FeishuPaneState()].observedOSCWorking = (FeishuBridgeSyncEngine.resolveActivityStatus(from: pane) == .working)
        topicStore.paneStates[pane.id, default: FeishuPaneState()].scheduledIdleSettleGeneration =
            (topicStore.paneStates[pane.id]?.scheduledIdleSettleGeneration ?? 0) &+ 1

        var updated = activeBinding
        if let newReplyID {
            updated.streamingMessageID = newReplyID
            updated.appendHistoricalCardID(newReplyID)
            if let sig = freshCardSig {
                topicStore.applyBindingTailState(
                    binding: &updated,
                    paneID: pane.id,
                    rawSignature: sig,
                    segmentIndex: 1,
                    pendingPrompt: prompt,
                    mentionOpenID: nil,
                    terminalText: ""
                )
            }
        } else {
            topicStore.recordExitCacheText("", for: pane.id)
        }
        updated.workspaceName = model.workspaceName
        updated.tabTitle = tabTitle
        updated.agentName = agentName
        updated.displayPath = displayPath
        updated.pendingTurnPrompt = prompt
        updated.pendingTurnSentAt = Date()
        updated.turnLaunchCommand = nil
        updated.notifyOpenID = turnMentionID
        updated.pendingCompletionNotifyOpenID = turnMentionID
        updated.pendingCompletionIsLocalTurn = nil
        updated.pendingTurnStartedAt = Date()
        updated.hasObservedTurnWorkingOrOutput = false
        updated.activityState = .working
        updated.lastUpdatedAt = Date()
        topicStore.setBinding(updated, for: pane.id)
        topicStore.paneStates[pane.id, default: FeishuPaneState()].lastPatchTime = Date()
        topicStore.persistBindings(immediate: true)

        scheduleDelayedSync(for: pane.id)
    }

    private func paneStillRunsAgent(_ pane: TerminalPane, binding: FeishuTopicBinding) -> Bool {
        let current = topicStore.binding(for: pane.id) ?? binding
        return !FeishuBridgeSyncEngine.hasAgentProcessExited(pane: pane, binding: current)
    }

    struct ClearedSessionMetadata: Equatable, Sendable {
        var sessionName: String?
        var sessionID: String?
    }

    /// Strips a leading `<agent>:` prefix from an identity key (e.g. `"claude:abc-123"` -> `"abc-123"`).
    nonisolated static func extractSessionID(fromIdentityKey raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2,
           CodingAgent(rawValue: String(parts[0])) != nil {
            let suffix = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            return suffix.isEmpty ? nil : suffix
        }
        return trimmed
    }

    /// Picks the best human-readable session name for the conversation being cleared:
    /// agent store title -> live pane title -> manual tab label -> binding title -> workspace name.
    nonisolated static func resolveClearedSessionName(
        adapterTitle: String?,
        paneTitle: String,
        tabLabel: String?,
        bindingTabTitle: String,
        workspaceName: String,
        agentName: String,
        detectedAgent: CodingAgent?,
        clearTemplate: String? = nil
    ) -> String? {
        let candidates: [String?] = [
            adapterTitle,
            paneTitle,
            tabLabel,
            bindingTabTitle,
            workspaceName
        ]
        for candidate in candidates {
            if let cleaned = cleanSessionNameCandidate(
                candidate,
                agentName: agentName,
                detectedAgent: detectedAgent,
                clearTemplate: clearTemplate
            ) {
                return cleaned
            }
        }
        return nil
    }

    private nonisolated static let shellBinaryNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "nu", "pwsh", "login", "fugueptylauncher"
    ]

    private nonisolated static func cleanSessionNameCandidate(
        _ raw: String?,
        agentName: String,
        detectedAgent: CodingAgent?,
        clearTemplate: String? = nil
    ) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized: String
        if detectedAgent == .claude || AgentTitleNormalizer.hasClaudeDingbatPrefix(trimmed) {
            normalized = AgentTitleNormalizer.sanitizedClaudeTitle(trimmed)
        } else {
            normalized = AgentTitleNormalizer.normalizedSingleLineTitle(trimmed, maxLength: 120) ?? ""
        }
        guard !normalized.isEmpty,
              !SessionClearTabNaming.isPlaceholderLabel(normalized, template: clearTemplate) else { return nil }
        let cleaned = FeishuStreamingCardBuilder.cardSubtitleText(normalized, agentName: agentName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        if shellBinaryNames.contains(lower)
            || lower == "new agent"
            || SessionClearTabNaming.isPlaceholderLabel(cleaned, template: clearTemplate) {
            return nil
        }
        if let agent = detectedAgent, TerminalAgentTitleCoordinator.isGenericAgentTitle(cleaned, for: agent) {
            return nil
        }
        if lower == agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return nil
        }
        return cleaned
    }

    func capturePreviousSessionMetadata(
        for pane: TerminalPane,
        in model: WorkspaceModel,
        binding: FeishuTopicBinding,
        tabLabel: String?,
        tabTitle: String,
        agentName: String
    ) async -> ClearedSessionMetadata {
        if let onCapturePreviousSessionMetadataForTesting {
            await onCapturePreviousSessionMetadataForTesting()
        }
        let resolvedProgram = FeishuBridgeSyncEngine.resolvedAgentProgramName(
            for: pane,
            existingAgentName: binding.agentName
        )
        let paneProgram = resolvedProgram.isEmpty ? pane.title : resolvedProgram
        let panePID = pane.controlMetrics.pid
        let paneForegroundGroup = pane.foregroundGroup
        let paneTitle = pane.title
        let bindingTabTitle = binding.tabTitle
        let workspaceName = model.workspaceName
        let cachedLocation = topicStore.paneStates[pane.id]?.lastSessionLocation?.location
        let clearedSuppression = topicStore.paneStates[pane.id]?.clearedSessionSuppression
        let cachedSessionKey = topicStore.paneStates[pane.id]?.activeAgentSessionKey
            ?? binding.agentSessionKey
            ?? pane.restoredAgentSessionKey
        let customSessionKey = syncEngine.sessionIdentityProvider?(pane)

        let probed: (sessionID: String?, adapterTitle: String?, agent: CodingAgent?)
        if let customSessionKey, !customSessionKey.isEmpty {
            let customParts = customSessionKey.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let customAgent = customParts.count == 2 ? CodingAgent(rawValue: String(customParts[0])) : nil
            if clearedSuppression?.suppresses(sessionKey: customSessionKey) == true {
                probed = (nil, nil, customAgent ?? cachedLocation?.agent)
            } else {
                let resolvedID = Self.extractSessionID(fromIdentityKey: customSessionKey)
                let matchingLocation = (cachedLocation?.identityKey == customSessionKey) ? cachedLocation : nil
                let title = await Task.detached(priority: .userInitiated) {
                    matchingLocation.flatMap { AgentRegistry.sessionTitle(for: $0) }
                }.value
                probed = (resolvedID, title, customAgent ?? cachedLocation?.agent)
            }
        } else {
            probed = await Task.detached(priority: .userInitiated) {
                let rawLiveLocation: AgentSessionLocation? = panePID > 0
                    ? AgentRegistry.locateSession(
                        programName: paneProgram,
                        pid: panePID,
                        foregroundGroup: paneForegroundGroup
                    )
                    : nil
                let liveLocation: AgentSessionLocation? = {
                    guard let loc = rawLiveLocation else { return nil }
                    if let clearedSuppression {
                        let reading = AgentTranscriptTailReader.shared.read(loc, includeSummary: false)
                        if clearedSuppression.evaluate(
                            sessionKey: loc.identityKey,
                            transcriptPath: loc.url.path,
                            renderedLines: reading?.lines ?? [],
                            fileInode: reading?.fileInode,
                            committedOffset: reading?.committedOffset,
                            renderedTurnStartOffsets: reading?.renderedTurnStartOffsets ?? [],
                            renderedTurnStartLineIndices: reading?.renderedTurnStartLineIndices ?? []
                        ).isSuppressed {
                            return nil
                        }
                    }
                    return loc
                }()
                // Never fall back to initial launch `argv` while a prior `/clear` suppression is
                // still active: a process launched as `agy --conversation A` that later moved to B
                // and cleared B must not report stale launch arg A on a consecutive `/clear`.
                let argvSession: (agent: CodingAgent, sessionID: String)? = (liveLocation == nil && clearedSuppression == nil && panePID > 0)
                    ? CodingAgent.locateSessionFromProcessArguments(
                        programName: paneProgram,
                        pid: panePID,
                        foregroundGroup: paneForegroundGroup
                    )
                    : nil
                let effectiveCachedKey: String? = (clearedSuppression != nil)
                    ? nil
                    : cachedSessionKey
                let resolvedID = liveLocation?.sessionID
                    ?? argvSession?.sessionID
                    ?? cachedLocation?.sessionID
                    ?? Self.extractSessionID(fromIdentityKey: effectiveCachedKey)
                let titleLocation: AgentSessionLocation? = {
                    if let liveLocation { return liveLocation }
                    if let cachedLocation, resolvedID == nil || cachedLocation.sessionID == resolvedID {
                        return cachedLocation
                    }
                    return nil
                }()
                let adapterTitle = titleLocation.flatMap { AgentRegistry.sessionTitle(for: $0) }
                let resolvedAgent = liveLocation?.agent
                    ?? argvSession?.agent
                    ?? cachedLocation?.agent
                return (resolvedID, adapterTitle, resolvedAgent)
            }.value
        }

        let clearTemplate = SessionClearTabNamingPreference.effectiveTemplate(model.preferencesStore.defaults)
        let detectedAgent = probed.agent
            ?? CodingAgent.detect(programName: paneProgram)
            ?? CodingAgent.detect(text: agentName)
        let sessionName = Self.resolveClearedSessionName(
            adapterTitle: probed.adapterTitle,
            paneTitle: paneTitle,
            tabLabel: tabLabel,
            bindingTabTitle: bindingTabTitle,
            workspaceName: workspaceName,
            agentName: agentName,
            detectedAgent: detectedAgent,
            clearTemplate: clearTemplate
        )
        return ClearedSessionMetadata(sessionName: sessionName, sessionID: probed.sessionID)
    }

    private func reportPromptNotDelivered(binding: FeishuTopicBinding) async {
        guard let card = try? FeishuStreamingCardBuilder.buildLauncherStatusCardData(
            title: "⚠️ \(L("Message Not Delivered"))",
            tagText: L("Exited"),
            tagColor: "neutral",
            bodyMarkdown: L("The agent in this terminal exited before your message reached it, so Fugue did not type it into the shell. Send it again to continue.")
        ) else { return }
        _ = await syncEngine.sendSessionCardWithRetry(for: binding, cardData: card)
    }

    /// How long after delivered text its Enter follows, when the pane's server does not press it
    /// itself (`TerminalPane.submitThroughServer`). Codex and TRAE take an Enter that follows typed
    /// text within 120 ms as part of a paste (a newline in their input, nothing sent).
    static let submitEnterDelay: TimeInterval = 0.25

    func deliverText(to pane: TerminalPane, text: String, submit: Bool, userInitiated: Bool = true) {
        guard !pane.isClosed else { return }
        textDeliveryObserver?(pane.id, text, submit)
        if !text.isEmpty {
            let encoded = TerminalInputController.encodedDeliveryBytes(for: text, engine: pane.engine)
            // A prompt (not a single key such as `y`): its server pastes it and presses Enter once
            // the terminal shows it, when it can.
            if submit, !TerminalInputController.isSingleKey(text),
               pane.submitThroughServer(encoded, userInitiated: userInitiated, origin: .feishuBridge) {
                return
            }
            pane.send(Data(encoded), userInitiated: userInitiated, origin: .feishuBridge)
        }
        if submit {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.submitEnterDelay) { [weak self, weak pane] in
                guard let self, let pane, !pane.isClosed else { return }
                _ = self.deliverKey(to: pane, keySpec: "enter", userInitiated: userInitiated)
            }
        }
    }

    @discardableResult
    func deliverKey(to pane: TerminalPane, keySpec: String, userInitiated: Bool = true) -> Bool {
        guard !pane.isClosed else { return false }
        let normalized = keySpec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        keyDeliveryObserver?(pane.id, normalized)
        switch normalized {
        case "esc":
            if userInitiated, pane.interruptThroughServer(origin: .feishuBridge) { return true }
            if let binding = TerminalKeyBinding.parse("escape") {
                return pane.sendKey(binding, userInitiated: userInitiated, origin: .feishuBridge)
            }
            pane.send(Data("\u{1b}".utf8), userInitiated: userInitiated, origin: .feishuBridge)
            return true
        case "return", "cr", "enter":
            if let binding = TerminalKeyBinding.parse("enter") {
                return pane.sendKey(binding, userInitiated: userInitiated, origin: .feishuBridge)
            }
            pane.send(Data("\r".utf8), userInitiated: userInitiated, origin: .feishuBridge)
            return true
        default:
            if let binding = TerminalKeyBinding.parse(normalized) {
                return pane.sendKey(binding, userInitiated: userInitiated, origin: .feishuBridge)
            }
            deliverText(to: pane, text: normalized, submit: true, userInitiated: userInitiated)
            return true
        }
    }

    /// Evaluates the post-HTTP screen after a bare `/clear`: returns an optional echo-only baseline
    /// prefix to absorb AND whether substantive non-echo desktop output already appeared beyond the
    /// echo (in which case `resumeSettleUntil` must NOT be re-armed so that output streams cleanly).
    static func bareClearEchoBaselineEvaluation(
        preClear: [String],
        postClear: [String]
    ) -> (baseline: [String]?, hasNonEchoOutput: Bool) {
        if postClear.isEmpty {
            return ([], false)
        }
        if postClear.starts(with: preClear) {
            var end = preClear.count
            while end < postClear.count, isBareClearEchoLine(postClear[end]) {
                end += 1
            }
            let hasNonEcho = end < postClear.count
            return (end > preClear.count ? Array(postClear[..<end]) : nil, hasNonEcho)
        }
        var leadingEchoEnd = 0
        while leadingEchoEnd < postClear.count, isBareClearEchoLine(postClear[leadingEchoEnd]) {
            leadingEchoEnd += 1
        }
        let hasNonEcho = leadingEchoEnd < postClear.count
        return (leadingEchoEnd > 0 ? Array(postClear[..<leadingEchoEnd]) : nil, hasNonEcho)
    }

    static func bareClearEchoBaseline(preClear: [String], postClear: [String]) -> [String]? {
        bareClearEchoBaselineEvaluation(preClear: preClear, postClear: postClear).baseline
    }

    private static func isBareClearEchoLine(_ line: String) -> Bool {
        var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        while let first = trimmed.first, first == ">" || first == "›" || first == "❯" || first == "$" {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespaces)
        }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 1 else { return false }
        return FeishuTerminalOutputSegmenter.isSlashClearCommand(trimmed)
    }

    func scheduleDelayedSync(for paneID: UUID) {
        for delay in [0.45, 1.25, 2.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak syncEngine] in
                syncEngine?.syncPane(paneID, force: true)
            }
        }
    }

    // MARK: - Cursor CLI AskQuestion Card Callbacks

    /// Answers or skips Cursor CLI's live `AskQuestion` form from an interactive Feishu Card 2.0
    /// button or form submission (`cursor_question_pick` / `cursor_question_submit`).
    func handleCursorQuestionAction(_ action: FeishuInboundCardAction) async -> [String: Any] {
        let blockRaw = (action.value["block_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let uuidStr = blockRaw.hasPrefix("block:") ? String(blockRaw.dropFirst("block:".count)) : blockRaw
        let paneFromBlock = UUID(uuidString: uuidStr).flatMap { syncEngine.locatePane($0)?.1 }
        let paneFromBinding = topicStore.findBinding(forCardAction: action).flatMap { syncEngine.locatePane($0.paneID)?.1 }
        guard let pane = paneFromBlock ?? paneFromBinding, !pane.isClosed else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: "未找到对应的终端标签页"
            )
        }

        let liveScreen = syncEngine.terminalCaptureProvider?(pane) ?? pane.capture()
        let agentHint = CodingAgent.detect(programName: pane.programName)
        guard let liveQuestion = AgentInteractiveQuestionParser.parseScreen(liveScreen, agentHint: agentHint) else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "info",
                toastContent: "该问题已在终端中回答或已关闭"
            )
        }

        let op = action.value["op"] ?? ""
        var selectedIndices: [Int] = []
        var customText: String? = nil
        var skip = false
        var toastMessage = "已提交回答到 \(liveQuestion.pickerKind.displayName)"

        if op == "cursor_question_pick" {
            let optVal = (action.value["option_index"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if optVal == "skip" {
                skip = true
                toastMessage = "已跳过 \(liveQuestion.pickerKind.displayName) 提问"
            } else if let idx = Int(optVal), idx >= 0, idx < liveQuestion.options.count {
                selectedIndices = [idx]
                let label = FeishuTranscriptExtractor.truncateInline(liveQuestion.options[idx].label, maxLength: 32)
                toastMessage = "已选择：\(label)"
            } else {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: "选项已变化，请按最新卡片选择"
                )
            }
        } else {
            // `cursor_question_submit` (multi-select checkboxes + custom text, or single-select custom text)
            for idx in 0..<liveQuestion.options.count {
                let raw = (action.formValue["opt_\(idx)"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if raw == "true" || raw == "1" || raw == "yes" || raw == "on" {
                    selectedIndices.append(idx)
                }
            }
            let rawCustom = (action.formValue["custom_answer"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawCustom.isEmpty {
                customText = rawCustom
            }
            if selectedIndices.isEmpty && customText == nil {
                return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                    toastType: "warning",
                    toastContent: "请至少选择一个选项或输入自定义回答"
                )
            }
        }

        let actions = AgentInteractiveQuestionParser.keyActions(
            for: liveQuestion,
            selectedIndices: selectedIndices,
            customText: customText,
            skip: skip
        )
        guard !actions.isEmpty else {
            return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
                toastType: "warning",
                toastContent: "无可发送的选项操作"
            )
        }

        // Dispatch keystrokes asynchronously so Feishu's 3-second card callback SLA returns immediately.
        let paneID = pane.id
        let pickerKind = liveQuestion.pickerKind
        Task { @MainActor [weak self, weak pane] in
            guard let self, let pane, !pane.isClosed else { return }
            await self.executeCursorPickerActions(actions, on: pane, pickerKind: pickerKind)
            self.topicStore.paneStates[paneID]?.lastSyncedSnapshot = nil
            self.scheduleDelayedSync(for: paneID)
        }
        return FeishuBridgeSlashHandlers.inlineCardCallbackResponse(
            toastType: "success",
            toastContent: toastMessage
        )
    }

    private func executeCursorPickerActions(
        _ actions: [CursorPickerAction],
        on pane: TerminalPane,
        pickerKind: AgentQuestionPickerKind = .cursor
    ) async {
        for action in actions {
            guard !pane.isClosed else { return }
            switch action {
            case .key("space"):
                pane.send(Data(" ".utf8), userInitiated: true)
                try? await Task.sleep(nanoseconds: 70_000_000)
            case .key(let name):
                _ = deliverKey(to: pane, keySpec: name, userInitiated: true)
                let waitNs: UInt64 = (name == "enter" || name == "escape") ? 220_000_000 : 70_000_000
                try? await Task.sleep(nanoseconds: waitNs)
            case .text(let text):
                deliverText(to: pane, text: text, submit: false, userInitiated: true)
                try? await Task.sleep(nanoseconds: 160_000_000)
            }
        }
        // Claude Code opens a final "Review your answers" / "Submit answers" confirmation screen
        // after multi-select or multi-question pickers: auto-confirm if it appeared.
        if pickerKind == .claude, !pane.isClosed {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let afterScreen = syncEngine.terminalCaptureProvider?(pane) ?? pane.capture()
            if AgentInteractiveQuestionParser.isClaudeReviewScreen(afterScreen) {
                _ = deliverKey(to: pane, keySpec: "enter", userInitiated: true)
            }
        }
    }
}
