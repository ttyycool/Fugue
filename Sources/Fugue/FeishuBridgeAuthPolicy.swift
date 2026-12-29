import AppKit
import Foundation
import FugueFoundation
import FugueControlProtocol

/// What the Mac's user is asked before an inbound Feishu event makes its sender the bot's owner.
struct FeishuOwnerPairingRequest: Equatable, Sendable {
    /// The Feishu `open_id` that would become the owner.
    var openID: String
    /// `true` for a direct message to the bot, `false` for a group conversation.
    var isDirectMessage: Bool
    /// The group's `chat_id`; empty for a direct message.
    var chatID: String
    /// The start of the message that asked, so the user can recognise it as their own; `nil` for a card button.
    var messagePreview: String?
}

/// Asks the Mac's user whether `request.openID` may become the bot's owner.
typealias FeishuOwnerPairingConfirmation = @MainActor (FeishuOwnerPairingRequest) async -> Bool

/// Owns inbound authorization policy (L2 Owner / L1 Collaborator / L0 Guest), fail-closed
/// auto-pairing transitions, collaborator grant allowlist management, mention/command text
/// hygiene, and `LockedLRUCache`-backed event/notification deduplication.
@MainActor
final class FeishuBridgeAuthPolicy {
    struct PairingTransition: Equatable {
        let targetID: String
        let receiveIDType: FeishuReceiveIDType
        let ownerOpenID: String
        let statusMessage: String
    }

    private let seenEventCache: LockedLRUCache<String, Bool>
    private let notifiedUnauthorizedTopicUsers: LockedLRUCache<String, Bool>
    /// The candidate whose owner-pairing question is on screen; only one is asked at a time.
    private var pendingOwnerCandidate: String?
    /// Candidates the user turned down, so repeating the message does not ask again.
    private let deniedOwnerCandidates: LockedLRUCache<String, Bool>

    init(maxSeenEvents: Int = 256, maxUnauthorizedUsers: Int = 1024) {
        self.seenEventCache = LockedLRUCache(capacity: maxSeenEvents)
        self.notifiedUnauthorizedTopicUsers = LockedLRUCache(capacity: maxUnauthorizedUsers)
        self.deniedOwnerCandidates = LockedLRUCache(capacity: maxUnauthorizedUsers)
    }

    // MARK: - Bounded Deduplication Caches

    func recordEventIDIfNew(_ eventID: String) -> Bool {
        guard !eventID.isEmpty else { return true }
        if seenEventCache.value(for: eventID) == true {
            return false
        }
        seenEventCache.set(true, for: eventID)
        return true
    }

    func shouldNotifyUnauthorizedUser(rootMessageID: String, senderOpenID: String) -> Bool {
        guard !rootMessageID.isEmpty, !senderOpenID.isEmpty else { return false }
        let dedupeKey = "\(rootMessageID)|\(senderOpenID)"
        if notifiedUnauthorizedTopicUsers.value(for: dedupeKey) == true {
            return false
        }
        notifiedUnauthorizedTopicUsers.set(true, for: dedupeKey)
        return true
    }

    func resetCaches() {
        seenEventCache.removeAll()
        notifiedUnauthorizedTopicUsers.removeAll()
        deniedOwnerCandidates.removeAll()
    }

    // MARK: - Owner Identity & Mention Resolution

    func effectiveOwnerOpenID(preferences: FeishuBridgePreferences) -> String {
        let explicit = preferences.trimmedOwnerOpenID
        if !explicit.isEmpty {
            return explicit
        }
        if preferences.effectiveReceiveIDType == .openID && !preferences.trimmedTargetID.isEmpty {
            return preferences.trimmedTargetID
        }
        return ""
    }

    func resolvedMentionOpenID(
        preferred candidate: String? = nil,
        fallbackToOwner: Bool = true,
        preferences: FeishuBridgePreferences,
        botOpenID: String?
    ) -> String? {
        if let clean = FeishuStreamingCardBuilder.sanitizedMentionOpenID(candidate),
           clean != botOpenID {
            return clean
        }
        if fallbackToOwner,
           let owner = FeishuStreamingCardBuilder.sanitizedMentionOpenID(effectiveOwnerOpenID(preferences: preferences)),
           owner != botOpenID {
            return owner
        }
        return nil
    }

    /// Strictly the recorded owner, never inferred from the chat or an unpaired bridge: a workspace
    /// session can open and type into every pane, so only this identity may start one.
    func isVerifiedOwner(openID: String, preferences: FeishuBridgePreferences) -> Bool {
        let owner = effectiveOwnerOpenID(preferences: preferences).trimmingCharacters(in: .whitespacesAndNewlines)
        return !owner.isEmpty && openID == owner
    }

    /// Fail-closed L2 Owner check for inbound messages.
    /// Rejects empty `senderOpenID` and rejects group chats when `ownerOpenID` has not been established.
    /// With no owner recorded, only the direct-message conversation the user chose as the target
    /// counts as the owner's. An unpaired bot has no owner: whoever messages it first must be
    /// confirmed on the Mac (`applyAutoPairIfNeeded`) before anything they send is acted on.
    func isOwnerMessage(_ msg: FeishuInboundMessage, preferences: FeishuBridgePreferences) -> Bool {
        let senderID = msg.senderOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !senderID.isEmpty else {
            FeishuBridgeLogger.auth.warning("Rejected inbound message with empty senderOpenID")
            return false
        }
        let ownerID = effectiveOwnerOpenID(preferences: preferences).trimmingCharacters(in: .whitespacesAndNewlines)
        if !ownerID.isEmpty {
            return senderID == ownerID
        }
        let target = preferences.trimmedTargetID
        if msg.chatType == "p2p" && !target.isEmpty && (msg.chatID == target || senderID == target) {
            return true
        }
        FeishuBridgeLogger.auth.warning("Rejected inbound message: ownerOpenID is empty for non-p2p target (chatType=\(msg.chatType, privacy: .public))")
        return false
    }

    /// Fail-closed L2 Owner check for card callbacks.
    /// Always requires a non-empty `operatorOpenID` matching the recorded `effectiveOwnerOpenID`.
    func isOwnerCardAction(_ action: FeishuInboundCardAction, preferences: FeishuBridgePreferences) -> Bool {
        let operatorID = action.operatorOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !operatorID.isEmpty else {
            FeishuBridgeLogger.auth.warning("Rejected card action with empty operatorOpenID")
            return false
        }
        let ownerID = effectiveOwnerOpenID(preferences: preferences).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ownerID.isEmpty else {
            FeishuBridgeLogger.auth.warning("Rejected card action: ownerOpenID is empty")
            return false
        }
        return operatorID == ownerID
    }

    // MARK: - Auto-Pairing Policy & State Transitions

    func evaluateAutoPairTransition(
        for event: FeishuInboundEvent,
        preferences: FeishuBridgePreferences
    ) -> PairingTransition? {
        guard preferences.trimmedTargetID.isEmpty else { return nil }
        let existingOwner = preferences.trimmedOwnerOpenID
        switch event {
        case .message(let msg):
            let senderID = msg.senderOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !senderID.isEmpty else {
                FeishuBridgeLogger.auth.warning("Refused auto-pair for message with empty senderOpenID")
                return nil
            }
            guard existingOwner.isEmpty || senderID == existingOwner else {
                FeishuBridgeLogger.auth.warning("Refused auto-pair for message from non-owner sender")
                return nil
            }
            // When waiting in DM pairing mode (`receiveIDType == .openID`, the default for manual
            // bot setup), only `p2p` direct messages may auto-pair so stray group traffic on an
            // existing bot never hijacks the target into a group chat. Explicit `.chatID` mode
            // still allows pairing a group chat while locking `ownerOpenID` to the pairing sender.
            if msg.chatType == "p2p" {
                return PairingTransition(
                    targetID: senderID,
                    receiveIDType: .openID,
                    ownerOpenID: existingOwner.isEmpty ? senderID : existingOwner,
                    statusMessage: L("Paired with your Feishu Direct Message automatically.")
                )
            } else if preferences.receiveIDType == .chatID, !msg.chatID.isEmpty {
                return PairingTransition(
                    targetID: msg.chatID,
                    receiveIDType: .chatID,
                    ownerOpenID: existingOwner.isEmpty ? senderID : existingOwner,
                    statusMessage: L("Paired with your Feishu conversation automatically.")
                )
            }
            FeishuBridgeLogger.auth.info("Ignored non-p2p message during DM auto-pairing (chatType=\(msg.chatType, privacy: .public))")
            return nil

        case .cardAction(let action):
            let operatorID = action.operatorOpenID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !operatorID.isEmpty else {
                FeishuBridgeLogger.auth.warning("Refused auto-pair for card action with empty operatorOpenID")
                return nil
            }
            guard existingOwner.isEmpty || operatorID == existingOwner else {
                FeishuBridgeLogger.auth.warning("Refused auto-pair for card action from non-owner operator")
                return nil
            }
            if preferences.receiveIDType == .chatID, !action.openChatID.isEmpty {
                return PairingTransition(
                    targetID: action.openChatID,
                    receiveIDType: .chatID,
                    ownerOpenID: existingOwner.isEmpty ? operatorID : existingOwner,
                    statusMessage: L("Paired with your Feishu conversation automatically.")
                )
            }
            return PairingTransition(
                targetID: operatorID,
                receiveIDType: .openID,
                ownerOpenID: existingOwner.isEmpty ? operatorID : existingOwner,
                statusMessage: L("Paired with your Feishu Direct Message automatically.")
            )
        }
    }

    /// Pairs the bot with the conversation `event` came from. When that would also make the sender
    /// the owner (none is recorded yet, as after a manual connect or a bot switch), the Mac's user
    /// is asked through `confirmOwner` first, and nothing is changed unless they allow it. Without
    /// a way to ask, the answer is no.
    @discardableResult
    func applyAutoPairIfNeeded(
        _ event: FeishuInboundEvent,
        preferences: FeishuBridgePreferences,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void,
        confirmOwner: FeishuOwnerPairingConfirmation?
    ) async -> String? {
        guard let transition = evaluateAutoPairTransition(for: event, preferences: preferences) else {
            return nil
        }
        let establishesOwner = preferences.trimmedOwnerOpenID.isEmpty
        if establishesOwner {
            let request = Self.ownerPairingRequest(for: event, candidate: transition.ownerOpenID)
            guard await isOwnerPairingAllowed(request, confirmOwner: confirmOwner) else {
                return nil
            }
        }
        var applied = false
        updatePreferences { next in
            // The question may have been on screen for a while: pair only if the bot is still
            // unpaired and, when an owner is being established, still has none.
            guard next.trimmedTargetID.isEmpty,
                  !establishesOwner || next.trimmedOwnerOpenID.isEmpty else {
                return
            }
            next.targetID = transition.targetID
            next.receiveIDType = transition.receiveIDType
            if next.ownerOpenID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                next.ownerOpenID = transition.ownerOpenID
            }
            applied = true
        }
        return applied ? transition.statusMessage : nil
    }

    private static func ownerPairingRequest(
        for event: FeishuInboundEvent,
        candidate: String
    ) -> FeishuOwnerPairingRequest {
        switch event {
        case .message(let msg):
            let isDirect = msg.chatType == "p2p"
            let text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return FeishuOwnerPairingRequest(
                openID: candidate,
                isDirectMessage: isDirect,
                chatID: isDirect ? "" : msg.chatID,
                messagePreview: text.isEmpty ? nil : String(text.prefix(200))
            )
        case .cardAction(let action):
            return FeishuOwnerPairingRequest(
                openID: candidate,
                isDirectMessage: action.openChatID.isEmpty,
                chatID: action.openChatID,
                messagePreview: nil
            )
        }
    }

    private func isOwnerPairingAllowed(
        _ request: FeishuOwnerPairingRequest,
        confirmOwner: FeishuOwnerPairingConfirmation?
    ) async -> Bool {
        guard let confirmOwner else {
            FeishuBridgeLogger.auth.warning("Refused owner pairing: no way to confirm it on this Mac")
            return false
        }
        if deniedOwnerCandidates.value(for: request.openID) == true {
            FeishuBridgeLogger.auth.warning("Refused owner pairing: this sender was already denied")
            return false
        }
        guard pendingOwnerCandidate == nil else {
            FeishuBridgeLogger.auth.info("Ignored owner pairing request while another is awaiting confirmation")
            return false
        }
        pendingOwnerCandidate = request.openID
        defer { pendingOwnerCandidate = nil }
        let allowed = await confirmOwner(request)
        if !allowed {
            deniedOwnerCandidates.set(true, for: request.openID)
            FeishuBridgeLogger.auth.notice("Owner pairing was denied on this Mac")
        }
        return allowed
    }

    // MARK: - L1 Collaborator Grant Allowlist Policy

    func revokeGrant(
        id: String,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) {
        updatePreferences { next in
            next.collaboratorGrants.removeAll { $0.id == id }
        }
    }

    func revokeAllGrants(
        preferences: FeishuBridgePreferences,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) {
        guard !preferences.collaboratorGrants.isEmpty else { return }
        updatePreferences { next in
            next.collaboratorGrants.removeAll()
        }
    }

    func pruneGrants(
        forClosedPaneIDs closedIDs: Set<UUID>,
        preferences: FeishuBridgePreferences,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) {
        guard !closedIDs.isEmpty, !preferences.collaboratorGrants.isEmpty else { return }
        let hadMatch = preferences.collaboratorGrants.contains {
            $0.scope == .topic && ($0.paneID.map(closedIDs.contains) ?? false)
        }
        guard hadMatch else { return }
        updatePreferences { next in
            next.collaboratorGrants.removeAll {
                $0.scope == .topic && ($0.paneID.map(closedIDs.contains) ?? false)
            }
        }
    }

    func pruneExpiredGrantsIfNeeded(
        preferences: FeishuBridgePreferences,
        now: Date = Date(),
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) {
        guard !preferences.collaboratorGrants.isEmpty else { return }
        let hasStale = preferences.collaboratorGrants.contains { grant in
            grant.isExpired(at: now) || (grant.remainingMessages != nil && (grant.remainingMessages ?? 0) <= 0)
        }
        guard hasStale else { return }
        updatePreferences { next in
            next.collaboratorGrants.removeAll { grant in
                grant.isExpired(at: now) || (grant.remainingMessages != nil && (grant.remainingMessages ?? 0) <= 0)
            }
        }
    }

    func matchingCollaboratorGrant(
        openID: String,
        chatID: String?,
        binding: FeishuTopicBinding?,
        preferences: FeishuBridgePreferences,
        now: Date = Date(),
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) -> FeishuCollaboratorGrant? {
        pruneExpiredGrantsIfNeeded(preferences: preferences, now: now, updatePreferences: updatePreferences)
        let cleanOpenID = openID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOpenID.isEmpty else { return nil }
        let cleanChatID = chatID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let candidates = preferences.collaboratorGrants.filter { grant in
            guard !grant.isExpired(at: now) else { return false }
            if let rem = grant.remainingMessages, rem <= 0 { return false }
            guard grant.granteeOpenID == "*" || grant.granteeOpenID == cleanOpenID else { return false }

            switch grant.scope {
            case .global:
                return true
            case .chat:
                let gChat = grant.chatID
                guard !gChat.isEmpty else { return false }
                return gChat == cleanChatID || gChat == (binding?.chatID ?? "")
            case .topic:
                guard let binding else { return false }
                // A session grant belongs to the chat it was given in: once the tab moves to another
                // group, that group's members do not inherit it.
                if !grant.chatID.isEmpty, !cleanChatID.isEmpty, grant.chatID != cleanChatID {
                    return false
                }
                if let gPane = grant.paneID, gPane == binding.paneID {
                    return true
                }
                if let gRoot = grant.rootMessageID, !gRoot.isEmpty, binding.matchesMessageID(gRoot) {
                    return true
                }
                return false
            }
        }

        return candidates.min { lhs, rhs in
            let lSpecific = lhs.granteeOpenID == cleanOpenID ? 0 : 1
            let rSpecific = rhs.granteeOpenID == cleanOpenID ? 0 : 1
            if lSpecific != rSpecific { return lSpecific < rSpecific }
            let scopeOrder: [FeishuCollaboratorScope] = [.topic, .chat, .global]
            let lRank = scopeOrder.firstIndex(of: lhs.scope) ?? 3
            let rRank = scopeOrder.firstIndex(of: rhs.scope) ?? 3
            return lRank < rRank
        }
    }

    func consumeCollaboratorQuotaIfNeeded(
        grantID: String,
        preferences: FeishuBridgePreferences,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) {
        guard let idx = preferences.collaboratorGrants.firstIndex(where: { $0.id == grantID }),
              let currentRem = preferences.collaboratorGrants[idx].remainingMessages else {
            return
        }
        let nextRem = currentRem - 1
        updatePreferences { next in
            guard let targetIdx = next.collaboratorGrants.firstIndex(where: { $0.id == grantID }) else { return }
            if nextRem <= 0 {
                next.collaboratorGrants.remove(at: targetIdx)
            } else {
                next.collaboratorGrants[targetIdx].remainingMessages = nextRem
            }
        }
    }

    // MARK: - Inbound Authorization & Message Text Helpers

    func isAuthorizedInboundEvent(
        _ event: FeishuInboundEvent,
        preferences: FeishuBridgePreferences,
        bindingForMessage: (FeishuInboundMessage) -> FeishuTopicBinding?,
        bindingForCardAction: (FeishuInboundCardAction) -> FeishuTopicBinding?,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
    ) -> Bool {
        switch event {
        case .message(let msg):
            if isOwnerMessage(msg, preferences: preferences) { return true }
            if let binding = bindingForMessage(msg),
               matchingCollaboratorGrant(
                   openID: msg.senderOpenID,
                   chatID: msg.chatID,
                   binding: binding,
                   preferences: preferences,
                   updatePreferences: updatePreferences
               ) != nil {
                return true
            }
            return false

        case .cardAction(let action):
            if isOwnerCardAction(action, preferences: preferences) { return true }
            if (action.value["op"] ?? "") == "open_web_terminal" {
                let binding = bindingForCardAction(action)
                if matchingCollaboratorGrant(
                    openID: action.operatorOpenID,
                    chatID: action.openChatID,
                    binding: binding,
                    preferences: preferences,
                    updatePreferences: updatePreferences
                ) != nil {
                    return true
                }
                return preferences.allowGuestReadOnlyWebTerminal
            }
            return false
        }
    }

    func isBotMentioned(
        in msg: FeishuInboundMessage,
        botOpenID: String?,
        botDisplayName: String?
    ) -> Bool {
        guard !msg.mentions.isEmpty else { return false }
        if let botOpenID, !botOpenID.isEmpty {
            return msg.mentions.contains { $0.openID == botOpenID }
        }
        if let botDisplayName, !botDisplayName.isEmpty {
            if msg.mentions.contains(where: { $0.name.caseInsensitiveCompare(botDisplayName) == .orderedSame }) {
                return true
            }
        }
        return msg.mentions.contains { !$0.openID.isEmpty || $0.key.hasPrefix("@_user_") }
    }

    func nonBotMentions(
        in msg: FeishuInboundMessage,
        botOpenID: String?,
        botDisplayName: String?
    ) -> [FeishuMessageMention] {
        let isThreadReply = !(msg.rootID ?? "").isEmpty || !(msg.parentID ?? "").isEmpty
        var filtered = msg.mentions.filter { mention in
            guard !mention.openID.isEmpty else { return false }
            if let botOpenID, !botOpenID.isEmpty, mention.openID == botOpenID {
                return false
            }
            if let botDisplayName, !botDisplayName.isEmpty,
               mention.name.caseInsensitiveCompare(botDisplayName) == .orderedSame {
                return false
            }
            return true
        }
        if botOpenID == nil, botDisplayName == nil, !isThreadReply, msg.chatType != "p2p", filtered.count > 1 {
            if let first = filtered.first,
               first.name.caseInsensitiveCompare("Fugue") == .orderedSame || first.name.caseInsensitiveCompare("Bot") == .orderedSame {
                filtered.removeFirst()
            }
        }
        return filtered
    }

    func sanitizeInboundMessageText(
        _ msg: FeishuInboundMessage,
        botOpenID: String?,
        botDisplayName: String?
    ) -> String {
        var text = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if isBotMentioned(in: msg, botOpenID: botOpenID, botDisplayName: botDisplayName),
           let botName = botDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !botName.isEmpty {
            let prefix = "@\(botName)"
            if text.lowercased().hasPrefix(prefix.lowercased()) {
                let after = text.dropFirst(prefix.count)
                if after.isEmpty || after.first?.isWhitespace == true || after.first == ":" || after.first == "：" {
                    text = String(after.drop { $0.isWhitespace || $0 == ":" || $0 == "：" })
                }
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func shouldTriggerSessionLauncher(
        for msg: FeishuInboundMessage,
        botOpenID: String?,
        botDisplayName: String?
    ) -> Bool {
        let isThreadReply = !(msg.rootID ?? "").isEmpty || !(msg.parentID ?? "").isEmpty
        guard !isThreadReply else { return false }
        if msg.chatType == "p2p" {
            return !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !msg.mentions.isEmpty
                || !msg.imageKeys.isEmpty
                || !msg.fileAttachments.isEmpty
        }
        return isBotMentioned(in: msg, botOpenID: botOpenID, botDisplayName: botDisplayName)
    }
}

/// Owns one-click QR bot registration, manual bot credential connection, connection testing,
/// and bot identity / avatar / group-scope synchronization.
/// The alert the app shows for a `FeishuOwnerPairingRequest`.
@MainActor
enum FeishuOwnerPairingPrompt {
    static func makeAlert(for request: FeishuOwnerPairingRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Make this Feishu user the owner of your Fugue bot?")
        var lines = [
            L("This bot has no owner yet, and someone has just messaged it. The owner can start agent sessions and type into your terminals from Feishu."),
            "",
            L(format: "Open ID: %@", request.openID),
            request.isDirectMessage
                ? L("Sent as a direct message to the bot")
                : L(format: "Sent in group chat %@", request.chatID),
        ]
        if let preview = request.messagePreview {
            // One line, so message text cannot pose as part of this alert.
            let flattened = preview.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            lines.append(L(format: "Message: %@", flattened))
        }
        lines.append("")
        lines.append(L("Allow only if you sent this yourself."))
        alert.informativeText = lines.joined(separator: "\n")
        // Deny comes first and is the default button, so pressing Return never grants ownership.
        alert.addButton(withTitle: L("Deny"))
        alert.addButton(withTitle: L("Allow"))
        return alert
    }

    static func confirm(_ request: FeishuOwnerPairingRequest) -> Bool {
        NSApp.requestUserAttention(.criticalRequest)
        return makeAlert(for: request).runModal() == .alertSecondButtonReturn
    }
}

@MainActor
final class FeishuBotAccountService {
    struct Callbacks {
        let preferences: () -> FeishuBridgePreferences
        let setPreferences: (FeishuBridgePreferences) -> Void
        let updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void
        let setStatusBanner: ((message: String, isError: Bool)?) -> Void
        let setIsTestingConnection: (Bool) -> Void
        let isTestingConnection: () -> Bool
        let setIsConnectingManualBot: (Bool) -> Void
        let isConnectingManualBot: () -> Bool
        let setRegistrationState: (FeishuBotRegistrationState) -> Void
        let registrationState: () -> FeishuBotRegistrationState
        let setDiscoveredChats: ([FeishuDiscoveredChat]) -> Void
        let discoveredChats: () -> [FeishuDiscoveredChat]
        let setBotDisplayName: (String?) -> Void
        let setBotOpenID: (String?) -> Void
        let setBotAvatarImage: (NSImage?) -> Void
        let setBoundChatName: (String?) -> Void
        let setBoundChatMode: (String?) -> Void
        let hasGroupAllMessageScope: () -> Bool?
        let setHasGroupAllMessageScope: (Bool?) -> Void
        let permissionAudit: () -> FeishuBotPermissionAudit
        let setPermissionAudit: (FeishuBotPermissionAudit) -> Void
        let permissionTopUpState: () -> FeishuBotRegistrationState
        let setPermissionTopUpState: (FeishuBotRegistrationState) -> Void
        let invalidateAuthCache: () async -> Void
        let startTransport: (FeishuBridgePreferences) -> Void
        let sendWelcomeCard: () -> Void
        let refreshBoundCards: () async -> Void
    }

    static let botNameDefaultsKey = "feishuBridgeCachedBotName"
    static let botOpenIDDefaultsKey = "feishuBridgeCachedBotOpenID"
    static let chatNameDefaultsKey = "feishuBridgeCachedChatName"
    static let chatModeDefaultsKey = "feishuBridgeCachedChatMode"

    private let defaults: UserDefaults
    private let messaging: FeishuBridgeMessaging
    private let registrationHTTPClient: FeishuRegistrationHTTPClient
    private let callbacks: Callbacks
    private var registrationTask: Task<Void, Never>?
    private var permissionTopUpTask: Task<Void, Never>?
    var permissionPropagationDelayNs: UInt64 = 2_000_000_000

    init(
        defaults: UserDefaults,
        messaging: FeishuBridgeMessaging,
        registrationHTTPClient: FeishuRegistrationHTTPClient,
        callbacks: Callbacks
    ) {
        self.defaults = defaults
        self.messaging = messaging
        self.registrationHTTPClient = registrationHTTPClient
        self.callbacks = callbacks
    }

    deinit {
        registrationTask?.cancel()
        registrationTask = nil
        permissionTopUpTask?.cancel()
        permissionTopUpTask = nil
    }

    static func avatarCacheURL() -> URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/feishu-bot-avatar.png")
    }

    func connectManualBot(
        domain: FeishuBridgeDomain,
        appID: String,
        appSecret: String,
        onSuccess: (() -> Void)? = nil
    ) {
        let cleanID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanSecret.isEmpty else {
            callbacks.setStatusBanner((L("Please enter both App ID and App Secret."), true))
            return
        }
        guard !callbacks.isConnectingManualBot() else { return }
        callbacks.setIsConnectingManualBot(true)
        callbacks.setStatusBanner(nil)

        var candidate = callbacks.preferences()
        let switchingBot = !candidate.trimmedAppID.isEmpty && candidate.trimmedAppID != cleanID
        if switchingBot {
            candidate.targetID = ""
            candidate.ownerOpenID = ""
            candidate.receiveIDType = .openID
        }
        candidate.domain = domain
        candidate.appID = cleanID
        candidate.appSecret = cleanSecret
        candidate.enabled = true
        if candidate.trimmedTargetID.isEmpty {
            let knownOwner = candidate.trimmedOwnerOpenID
            if !knownOwner.isEmpty {
                candidate.targetID = knownOwner
                candidate.receiveIDType = .openID
            } else {
                candidate.receiveIDType = .openID
            }
        }

        Task {
            do {
                try await messaging.validateCredentials(preferences: candidate)
                let chats = (try? await messaging.listChats(preferences: candidate, limit: 50)) ?? []
                // Never auto-bind a single group from `/im/v1/chats`: that API only lists group
                // chats, so manual bot setup defaults to Direct Message pairing (and users can
                // switch to any group chat_id explicitly in Settings).
                callbacks.setIsConnectingManualBot(false)
                callbacks.setDiscoveredChats(chats)
                callbacks.setPreferences(candidate)
                if candidate.trimmedTargetID.isEmpty {
                    callbacks.setStatusBanner((L("Bot connected! Send a direct message to it in Feishu, then confirm the pairing request on this Mac."), false))
                } else {
                    callbacks.setStatusBanner((L("Bot connected and ready."), false))
                    callbacks.sendWelcomeCard()
                }
                onSuccess?()
            } catch {
                callbacks.setIsConnectingManualBot(false)
                callbacks.setStatusBanner((error.localizedDescription, true))
            }
        }
    }

    func refreshDiscoveredChats() {
        let snapshot = callbacks.preferences()
        guard snapshot.hasCredentials else { return }
        Task {
            guard let chats = try? await messaging.listChats(preferences: snapshot, limit: 50),
                  callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }
            callbacks.setDiscoveredChats(chats)
        }
    }

    func refreshBotIdentity() {
        let snapshot = callbacks.preferences()
        guard snapshot.hasCredentials else { return }
        Task {
            let identity = await messaging.fetchIdentity(preferences: snapshot)
            guard callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }

            if let botName = identity.botName, !botName.isEmpty {
                callbacks.setBotDisplayName(botName)
                defaults.set(botName, forKey: Self.botNameDefaultsKey)
            }
            if let openID = identity.botOpenID, !openID.isEmpty {
                callbacks.setBotOpenID(openID)
                defaults.set(openID, forKey: Self.botOpenIDDefaultsKey)
            }
            if snapshot.effectiveReceiveIDType == .openID || snapshot.trimmedTargetID.isEmpty {
                let mode = snapshot.trimmedTargetID.isEmpty ? nil : "p2p"
                callbacks.setBoundChatName(nil)
                callbacks.setBoundChatMode(mode)
                defaults.removeObject(forKey: Self.chatNameDefaultsKey)
                defaults.set(mode, forKey: Self.chatModeDefaultsKey)
            } else {
                if let chatName = identity.chatName, !chatName.isEmpty {
                    callbacks.setBoundChatName(chatName)
                    defaults.set(chatName, forKey: Self.chatNameDefaultsKey)
                }
                if let chatMode = identity.chatMode {
                    callbacks.setBoundChatMode(chatMode)
                    defaults.set(chatMode, forKey: Self.chatModeDefaultsKey)
                }
            }

            if let avatarURL = identity.avatarURL,
               let data = await messaging.downloadAvatarData(from: avatarURL),
               let image = NSImage(data: data) {
                callbacks.setBotAvatarImage(image)
                if defaults === UserDefaults.standard {
                    let url = Self.avatarCacheURL()
                    FeishuTopicStore.enqueueAsyncPersistence {
                        do {
                            try FileManager.default.createDirectory(
                                at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try data.write(to: url, options: .atomic)
                        } catch {
                            FeishuBridgeLogger.lifecycle.warning("Failed to cache bot avatar: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                }
            }

            if callbacks.discoveredChats().isEmpty,
               let chats = try? await messaging.listChats(preferences: snapshot, limit: 50) {
                callbacks.setDiscoveredChats(chats)
            }

            await self.performPermissionAudit(
                for: snapshot,
                retryOnceIfIncomplete: false,
                surfaceUnavailable: false
            )
        }
    }

    func auditBotPermissions(userInitiated: Bool = true) {
        let snapshot = callbacks.preferences()
        guard snapshot.hasCredentials else { return }
        if userInitiated || callbacks.permissionAudit().status == .unknown {
            callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                status: .checking,
                checkedAt: callbacks.permissionAudit().checkedAt
            ))
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performPermissionAudit(
                for: snapshot,
                retryOnceIfIncomplete: false,
                surfaceUnavailable: userInitiated
            )
        }
    }

    private func probeGroupScopeFallback(for snapshot: FeishuBridgePreferences) async {
        let probeChatID: String?
        if snapshot.effectiveReceiveIDType == .chatID, snapshot.trimmedTargetID.hasPrefix("oc_") {
            probeChatID = snapshot.trimmedTargetID
        } else {
            probeChatID = callbacks.discoveredChats().first?.id
        }
        if let probeChatID,
           let granted = await messaging.probeGroupAllMessageScope(chatID: probeChatID, preferences: snapshot),
           callbacks.preferences().trimmedAppID == snapshot.trimmedAppID {
            let changed = callbacks.hasGroupAllMessageScope() != granted
            callbacks.setHasGroupAllMessageScope(granted)
            if changed {
                await callbacks.refreshBoundCards()
            }
        }
    }

    private func performPermissionAudit(
        for snapshot: FeishuBridgePreferences,
        retryOnceIfIncomplete: Bool,
        surfaceUnavailable: Bool
    ) async {
        guard snapshot.hasCredentials else { return }
        var fetchResult = await messaging.fetchAppScopes(preferences: snapshot)

        if retryOnceIfIncomplete {
            let needsRetry: Bool
            switch fetchResult {
            case .missingSelfManageScope:
                needsRetry = true
            case .granted(let tenant, _):
                needsRetry = FeishuSetupPlan.requiredScopes.contains { !tenant.contains($0) }
            case .unavailable:
                needsRetry = false
            }
            if needsRetry {
                if permissionPropagationDelayNs > 0 {
                    try? await Task.sleep(nanoseconds: permissionPropagationDelayNs)
                }
                guard callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }
                fetchResult = await messaging.fetchAppScopes(preferences: snapshot)
            }
        }

        guard callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }
        let now = Date()

        switch fetchResult {
        case .granted(let tenant, _):
            let missing = FeishuSetupPlan.requiredScopes.filter { !tenant.contains($0) }
            let grantedCount = FeishuSetupPlan.requiredScopes.count - missing.count
            let groupGranted = tenant.contains(FeishuSetupPlan.groupAllMessageScope)
            let groupChanged = callbacks.hasGroupAllMessageScope() != groupGranted
            callbacks.setHasGroupAllMessageScope(groupGranted)
            if missing.isEmpty {
                callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                    status: .complete(grantedCount: grantedCount),
                    checkedAt: now
                ))
            } else {
                callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                    status: .missingScopes(missing: missing, grantedCount: grantedCount),
                    checkedAt: now
                ))
            }
            if groupChanged {
                await callbacks.refreshBoundCards()
            }

        case .missingSelfManageScope:
            await probeGroupScopeFallback(for: snapshot)
            guard callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }
            var inferred = [FeishuSetupPlan.selfManageScope]
            if callbacks.hasGroupAllMessageScope() == false {
                inferred.append(FeishuSetupPlan.groupAllMessageScope)
            }
            callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                status: .needsSelfManageScope(inferredMissing: inferred),
                checkedAt: now
            ))

        case .unavailable(let detail):
            await probeGroupScopeFallback(for: snapshot)
            guard callbacks.preferences().trimmedAppID == snapshot.trimmedAppID else { return }
            if callbacks.hasGroupAllMessageScope() == false {
                callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                    status: .missingScopes(
                        missing: [FeishuSetupPlan.groupAllMessageScope],
                        grantedCount: max(0, FeishuSetupPlan.requiredScopes.count - 1)
                    ),
                    checkedAt: now
                ))
            } else if surfaceUnavailable {
                callbacks.setPermissionAudit(FeishuBotPermissionAudit(
                    status: .unavailable(detail),
                    checkedAt: now
                ))
            }
        }
    }

    func testConnection() {
        guard !callbacks.isTestingConnection() else { return }
        let snapshotPrefs = callbacks.preferences()
        guard snapshotPrefs.hasCredentials else {
            callbacks.setStatusBanner((L("Enter App ID and App Secret before testing."), true))
            return
        }
        callbacks.setIsTestingConnection(true)
        callbacks.setStatusBanner(nil)
        Task {
            do {
                try await messaging.validateCredentials(preferences: snapshotPrefs)
                callbacks.setIsTestingConnection(false)
                callbacks.setStatusBanner((L("Feishu authentication succeeded."), false))
                if snapshotPrefs.enabled {
                    callbacks.startTransport(snapshotPrefs)
                }
            } catch {
                callbacks.setIsTestingConnection(false)
                callbacks.setStatusBanner((error.localizedDescription, true))
            }
        }
    }

    func startOneClickBotRegistration(preferredDomain: FeishuBridgeDomain? = nil) {
        cancelOneClickBotRegistration()
        cancelPermissionTopUp()
        let initialDomain = preferredDomain ?? callbacks.preferences().domain
        var currentAccountsBase = FeishuBotRegistrationFlow.accountsDomain(for: initialDomain)
        callbacks.setRegistrationState(.requestingCode)
        callbacks.setStatusBanner(nil)

        let requestOptions = FeishuRegistrationRequestOptions(
            sourceTag: "fugue",
            appPreset: FeishuSetupPlan.defaultRegistrationAppPreset,
            addons: FeishuSetupPlan.defaultRegistrationAddons(),
            createOnly: true,
            existingAppID: nil
        )

        let httpClient = registrationHTTPClient
        registrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let beginResp = try await FeishuBotRegistrationFlow.begin(
                    accountsBase: currentAccountsBase,
                    sourceTag: requestOptions.sourceTag,
                    options: requestOptions,
                    httpClient: httpClient
                )
                guard !Task.isCancelled else { return }
                self.callbacks.setRegistrationState(.waitingForScan(
                    verificationURL: beginResp.verificationURL,
                    expireIn: beginResp.expireIn,
                    statusHint: nil
                ))

                var pollInterval = max(1, beginResp.interval)
                let deadline = Date().addingTimeInterval(TimeInterval(beginResp.expireIn))
                var switchedToLark = false

                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: UInt64(pollInterval) * 1_000_000_000)
                    guard !Task.isCancelled else { return }

                    let outcome = try await FeishuBotRegistrationFlow.pollOnce(
                        accountsBase: currentAccountsBase,
                        deviceCode: beginResp.deviceCode,
                        httpClient: httpClient
                    )
                    guard !Task.isCancelled else { return }

                    switch outcome {
                    case .pending(let brand):
                        if !switchedToLark, brand?.lowercased() == "lark" {
                            switchedToLark = true
                            currentAccountsBase = FeishuBotRegistrationFlow.defaultLarkAccountsBase
                            self.callbacks.setRegistrationState(.waitingForScan(
                                verificationURL: beginResp.verificationURL,
                                expireIn: beginResp.expireIn,
                                statusHint: L("Switched to Lark international domain…")
                            ))
                        }
                    case .slowDown(let brand):
                        pollInterval += 5
                        if !switchedToLark, brand?.lowercased() == "lark" {
                            switchedToLark = true
                            currentAccountsBase = FeishuBotRegistrationFlow.defaultLarkAccountsBase
                        }
                    case .completed(let creds):
                        let resolvedDomain: FeishuBridgeDomain = creds.tenantBrand.lowercased() == "lark" ? .lark : initialDomain
                        self.callbacks.updatePreferences { next in
                            next.enabled = true
                            next.domain = resolvedDomain
                            next.appID = creds.appID
                            next.appSecret = creds.appSecret
                            if !creds.openID.isEmpty {
                                next.targetID = creds.openID
                                next.receiveIDType = .openID
                                next.ownerOpenID = creds.openID
                            }
                        }
                        self.callbacks.setRegistrationState(.succeeded(
                            appID: creds.appID,
                            openID: creds.openID.isEmpty ? nil : creds.openID,
                            tenantBrand: creds.tenantBrand
                        ))
                        self.callbacks.setStatusBanner((L("Personal bot created and connected automatically."), false))
                        self.callbacks.sendWelcomeCard()

                        let updatedPrefs = self.callbacks.preferences()
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            _ = await self.messaging.ensureWebSocketAppConfig(preferences: updatedPrefs)
                            await self.performPermissionAudit(
                                for: updatedPrefs,
                                retryOnceIfIncomplete: true,
                                surfaceUnavailable: false
                            )
                        }
                        return
                    case .failed(_, let message):
                        self.callbacks.setRegistrationState(.failed(message))
                        self.callbacks.setStatusBanner((message, true))
                        return
                    }
                }

                if !Task.isCancelled {
                    let expiredMsg = L("QR code expired. Please start again.")
                    self.callbacks.setRegistrationState(.failed(expiredMsg))
                    self.callbacks.setStatusBanner((expiredMsg, true))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.callbacks.setRegistrationState(.failed(error.localizedDescription))
                self.callbacks.setStatusBanner((error.localizedDescription, true))
            }
        }
    }

    func cancelOneClickBotRegistration() {
        registrationTask?.cancel()
        registrationTask = nil
        if callbacks.registrationState().isActive {
            callbacks.setRegistrationState(.idle)
        }
    }

    func startPermissionTopUp() {
        cancelPermissionTopUp()
        let snapshotPrefs = callbacks.preferences()
        let targetAppID = snapshotPrefs.trimmedAppID
        guard snapshotPrefs.hasCredentials, !targetAppID.isEmpty else { return }

        let requestedScopes: [String]
        if case .missingScopes(let missing, _) = callbacks.permissionAudit().status, !missing.isEmpty {
            requestedScopes = missing
        } else {
            requestedScopes = FeishuSetupPlan.requiredScopes
        }

        let initialDomain = snapshotPrefs.domain
        var currentAccountsBase = FeishuBotRegistrationFlow.accountsDomain(for: initialDomain)
        callbacks.setPermissionTopUpState(.requestingCode)
        callbacks.setStatusBanner(nil)

        let requestOptions = FeishuRegistrationRequestOptions(
            sourceTag: "fugue",
            appPreset: nil,
            addons: FeishuSetupPlan.defaultRegistrationAddons(
                tenantScopes: requestedScopes,
                includeEventsAndCallbacks: true
            ),
            createOnly: false,
            existingAppID: targetAppID
        )

        let httpClient = registrationHTTPClient
        permissionTopUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let beginResp = try await FeishuBotRegistrationFlow.begin(
                    accountsBase: currentAccountsBase,
                    sourceTag: requestOptions.sourceTag,
                    options: requestOptions,
                    httpClient: httpClient
                )
                guard !Task.isCancelled else { return }
                self.callbacks.setPermissionTopUpState(.waitingForScan(
                    verificationURL: beginResp.verificationURL,
                    expireIn: beginResp.expireIn,
                    statusHint: nil
                ))

                var pollInterval = max(1, beginResp.interval)
                let deadline = Date().addingTimeInterval(TimeInterval(beginResp.expireIn))
                var switchedToLark = false

                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: UInt64(pollInterval) * 1_000_000_000)
                    guard !Task.isCancelled else { return }

                    let outcome = try await FeishuBotRegistrationFlow.pollOnce(
                        accountsBase: currentAccountsBase,
                        deviceCode: beginResp.deviceCode,
                        httpClient: httpClient
                    )
                    guard !Task.isCancelled else { return }

                    switch outcome {
                    case .pending(let brand):
                        if !switchedToLark, brand?.lowercased() == "lark" {
                            switchedToLark = true
                            currentAccountsBase = FeishuBotRegistrationFlow.defaultLarkAccountsBase
                            self.callbacks.setPermissionTopUpState(.waitingForScan(
                                verificationURL: beginResp.verificationURL,
                                expireIn: beginResp.expireIn,
                                statusHint: L("Switched to Lark international domain…")
                            ))
                        }
                    case .slowDown(let brand):
                        pollInterval += 5
                        if !switchedToLark, brand?.lowercased() == "lark" {
                            switchedToLark = true
                            currentAccountsBase = FeishuBotRegistrationFlow.defaultLarkAccountsBase
                        }
                    case .completed(let creds):
                        guard creds.appID == targetAppID else {
                            let mismatchMsg = L("Confirmed a different Feishu app. Keeping your current bot unchanged.")
                            self.callbacks.setPermissionTopUpState(.failed(mismatchMsg))
                            self.callbacks.setStatusBanner((mismatchMsg, true))
                            return
                        }
                        if creds.appSecret != self.callbacks.preferences().trimmedAppSecret {
                            self.callbacks.updatePreferences { next in
                                next.appSecret = creds.appSecret
                            }
                        }
                        await self.callbacks.invalidateAuthCache()
                        let latestPrefs = self.callbacks.preferences()
                        _ = await self.messaging.ensureWebSocketAppConfig(preferences: latestPrefs)
                        await self.performPermissionAudit(
                            for: latestPrefs,
                            retryOnceIfIncomplete: true,
                            surfaceUnavailable: true
                        )
                        self.callbacks.setPermissionTopUpState(.succeeded(
                            appID: creds.appID,
                            openID: creds.openID.isEmpty ? nil : creds.openID,
                            tenantBrand: creds.tenantBrand
                        ))
                        if self.callbacks.permissionAudit().needsAttention {
                            self.callbacks.setStatusBanner((L("Permissions updated; some scopes still need confirmation or admin approval in Feishu Console."), false))
                        } else {
                            self.callbacks.setStatusBanner((L("Bot permissions updated and verified."), false))
                        }
                        return
                    case .failed(_, let message):
                        self.callbacks.setPermissionTopUpState(.failed(message))
                        self.callbacks.setStatusBanner((message, true))
                        return
                    }
                }

                if !Task.isCancelled {
                    let expiredMsg = L("QR code expired. Please start again.")
                    self.callbacks.setPermissionTopUpState(.failed(expiredMsg))
                    self.callbacks.setStatusBanner((expiredMsg, true))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.callbacks.setPermissionTopUpState(.failed(error.localizedDescription))
                self.callbacks.setStatusBanner((error.localizedDescription, true))
            }
        }
    }

    func cancelPermissionTopUp() {
        permissionTopUpTask?.cancel()
        permissionTopUpTask = nil
        if callbacks.permissionTopUpState().isActive {
            callbacks.setPermissionTopUpState(.idle)
        }
    }

    func clearPersistedIdentityMetadata() {
        defaults.removeObject(forKey: Self.botNameDefaultsKey)
        defaults.removeObject(forKey: Self.botOpenIDDefaultsKey)
        defaults.removeObject(forKey: Self.chatNameDefaultsKey)
        defaults.removeObject(forKey: Self.chatModeDefaultsKey)
        if defaults === UserDefaults.standard {
            let avatarURL = Self.avatarCacheURL()
            FeishuTopicStore.enqueueAsyncPersistence {
                do {
                    if FileManager.default.fileExists(atPath: avatarURL.path) {
                        try FileManager.default.removeItem(at: avatarURL)
                    }
                } catch {
                    FeishuBridgeLogger.lifecycle.warning("Failed to remove cached bot avatar: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}
