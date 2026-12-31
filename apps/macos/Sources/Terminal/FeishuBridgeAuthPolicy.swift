import AppKit
import Foundation
import FugueFoundation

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

/// Makes the first person to message a bot without an owner its owner, once the Mac's user allows
/// it. fugue-server decides everything else about who may do what in Feishu.
@MainActor
final class FeishuOwnerPairing {
    struct PairingTransition: Equatable {
        let targetID: String
        let receiveIDType: FeishuReceiveIDType
        let ownerOpenID: String
        let statusMessage: String
    }

    private let seenEventCache: LockedLRUCache<String, Bool>
    /// The candidate whose owner-pairing question is on screen; only one is asked at a time.
    private var pendingOwnerCandidate: String?
    /// Candidates the user turned down, so repeating the message does not ask again.
    private let deniedOwnerCandidates: LockedLRUCache<String, Bool>

    init(maxSeenEvents: Int = 256, maxDeniedCandidates: Int = 1024) {
        self.seenEventCache = LockedLRUCache(capacity: maxSeenEvents)
        self.deniedOwnerCandidates = LockedLRUCache(capacity: maxDeniedCandidates)
    }

    func recordEventIDIfNew(_ eventID: String) -> Bool {
        guard !eventID.isEmpty else { return true }
        if seenEventCache.value(for: eventID) == true {
            return false
        }
        seenEventCache.set(true, for: eventID)
        return true
    }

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
    func pairIfNeeded(
        _ event: FeishuInboundEvent,
        preferences: FeishuBridgePreferences,
        updatePreferences: ((inout FeishuBridgePreferences) -> Void) -> Void,
        confirmOwner: FeishuOwnerPairingConfirmation?
    ) async -> String? {
        guard let transition = evaluateAutoPairTransition(for: event, preferences: preferences),
              recordEventIDIfNew(event.eventID) else {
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
}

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
