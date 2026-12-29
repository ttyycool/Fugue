import Foundation

/// Concrete delivery destination resolved from a scheduled task's target and bridge preferences.
enum FeishuResolvedScheduleDestination: Equatable, Sendable {
    case direct(openID: String)
    case group(chatID: String)

    var receiveID: String {
        switch self {
        case .direct(let openID): return openID
        case .group(let chatID): return chatID
        }
    }

    var receiveIDType: FeishuReceiveIDType {
        switch self {
        case .direct: return .openID
        case .group: return .chatID
        }
    }

    var chatType: String {
        switch self {
        case .direct: return "p2p"
        case .group: return "group"
        }
    }

    var groupChatID: String? {
        if case .group(let chatID) = self {
            return chatID
        }
        return nil
    }
}

enum FeishuScheduleTargetResolutionError: LocalizedError, Equatable, Sendable {
    case missingOwner
    case invalidGroupChatID(String)

    var errorDescription: String? {
        switch self {
        case .missingOwner:
            return L("Cannot deliver scheduled task to Direct Message because no Feishu owner is configured. Send a DM to the bot in Feishu to pair first.")
        case .invalidGroupChatID(let raw):
            return L(format: "Group target chat ID must start with oc_: %@", raw)
        }
    }
}

/// Concrete destination resolved for a scheduled-task alert (failure, blocked, missed, calendar),
/// recording whether resolution fell back from an unavailable target to the owner's Direct Message.
struct FeishuResolvedAlertDestination: Equatable, Sendable {
    var destination: FeishuResolvedScheduleDestination
    var usedFallbackToDirect: Bool
    var fallbackReason: String?
}

/// Pure, unit-testable routing and bidirectional group-exclusivity rules for scheduled tasks.
enum FeishuScheduleRouting {
    /// Resolves where `task` should post its results under `preferences`.
    /// - `.inherit` follows `preferences.scheduleDefaultTarget` (falling back to `.direct`).
    /// - `.direct` addresses the owner's `open_id` (`preferences.trimmedOwnerOpenID`, or `preferences.trimmedTargetID` when it is `ou_...`), failing with `.missingOwner` if neither is set.
    /// - `.group(chatID:)` addresses that group chat ID.
    static func resolveDestination(
        for task: FeishuScheduledTask,
        preferences: FeishuBridgePreferences
    ) throws -> FeishuResolvedScheduleDestination {
        try resolveDestination(for: task.target, preferences: preferences)
    }

    /// Resolves a concrete destination for a `FeishuScheduleTarget` under `preferences`.
    static func resolveDestination(
        for target: FeishuScheduleTarget,
        preferences: FeishuBridgePreferences
    ) throws -> FeishuResolvedScheduleDestination {
        let effectiveTarget = target.resolved(defaultTarget: preferences.scheduleDefaultTarget)
        switch effectiveTarget {
        case .inherit, .direct:
            let ownerOpenID = resolvedDirectOpenID(preferences: preferences)
            guard !ownerOpenID.isEmpty else {
                throw FeishuScheduleTargetResolutionError.missingOwner
            }
            return .direct(openID: ownerOpenID)
        case .group(let rawChatID):
            let trimmed = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(trimmed) else {
                throw FeishuScheduleTargetResolutionError.invalidGroupChatID(rawChatID)
            }
            return .group(chatID: trimmed)
        }
    }

    /// Resolves where a scheduled-task alert (consecutive failure, blocked reminder, missed execution,
    /// or work-calendar alert) should be delivered.
    /// - `.inherit` follows `preferences.scheduleDefaultTarget` (defaulting to `.direct`).
    /// - `.direct` addresses the owner's Direct Message.
    /// - `.group(chatID:)` addresses that group unless it is invalid or rejected by `groupValidator`,
    ///   in which case it falls back to the owner's Direct Message and records `usedFallbackToDirect = true`.
    static func resolveAlertDestination(
        for target: FeishuScheduleTarget,
        preferences: FeishuBridgePreferences,
        groupValidator: ((String) -> String?)? = nil
    ) throws -> FeishuResolvedAlertDestination {
        let effectiveTarget = target.resolved(defaultTarget: preferences.scheduleDefaultTarget)
        switch effectiveTarget {
        case .inherit, .direct:
            let direct = try resolveDestination(for: .direct, preferences: preferences)
            return FeishuResolvedAlertDestination(
                destination: direct,
                usedFallbackToDirect: false,
                fallbackReason: nil
            )
        case .group(let rawChatID):
            let trimmed = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            let failureReason: String?
            if !FeishuScheduleTarget.isValidGroupChatID(trimmed) {
                failureReason = FeishuScheduleTargetResolutionError.invalidGroupChatID(rawChatID).localizedDescription
            } else if let rejection = groupValidator?(trimmed), !rejection.isEmpty {
                failureReason = rejection
            } else {
                return FeishuResolvedAlertDestination(
                    destination: .group(chatID: trimmed),
                    usedFallbackToDirect: false,
                    fallbackReason: nil
                )
            }
            let fallbackDirect = try resolveDestination(for: .direct, preferences: preferences)
            return FeishuResolvedAlertDestination(
                destination: fallbackDirect,
                usedFallbackToDirect: true,
                fallbackReason: failureReason
            )
        }
    }

    static func resolvedDirectOpenID(preferences: FeishuBridgePreferences) -> String {
        let owner = preferences.trimmedOwnerOpenID
        if !owner.isEmpty {
            return owner
        }
        let target = preferences.trimmedTargetID
        if target.hasPrefix("ou_"), target.count > 3, !target.contains(where: { $0.isWhitespace || $0.isNewline }) {
            return target
        }
        return ""
    }

    /// Returns `true` when `chatID` is currently bound as a regular session group:
    /// - it has a flat group binding in `groupBindings`, OR
    /// - it has an active (non-exited) topic binding in `boundTopics` that was NOT created by a scheduled task.
    static func isSessionBoundGroup(
        chatID: String,
        groupBindings: [String: FeishuGroupBinding],
        boundTopics: [UUID: FeishuTopicBinding],
        exitedRootMessageIDs: Set<String> = []
    ) -> Bool {
        let cleanChatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeishuScheduleTarget.isValidGroupChatID(cleanChatID) else { return false }

        if groupBindings[cleanChatID] != nil
            || groupBindings.values.contains(where: { $0.chatID.trimmingCharacters(in: .whitespacesAndNewlines) == cleanChatID }) {
            return true
        }

        for binding in boundTopics.values {
            guard !binding.isScheduledTaskTopic else { continue }
            guard binding.activityState != .exited else { continue }

            let rootIDs = binding.allRootMessageIDs
            if rootIDs.isEmpty {
                let boundChat = binding.chatID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if boundChat == cleanChatID && binding.chatType != "p2p" {
                    return true
                }
                continue
            }

            for rootID in rootIDs where !exitedRootMessageIDs.contains(rootID) {
                let boundChat = binding.chatID(forRoot: rootID)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard boundChat == cleanChatID else { continue }
                if binding.chatType(forRoot: rootID) != "p2p" {
                    return true
                }
            }
        }
        return false
    }

    /// Returns all `oc_...` group chat IDs referenced by `defaultTarget` or any non-completed task in `tasks`.
    static func dedicatedScheduleGroupIDs(
        defaultTarget: FeishuScheduleTarget,
        tasks: [FeishuScheduledTask]
    ) -> Set<String> {
        var result = Set<String>()
        if case .group(let rawChatID) = defaultTarget {
            let trimmed = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            if FeishuScheduleTarget.isValidGroupChatID(trimmed) {
                result.insert(trimmed)
            }
        }
        for task in tasks where task.state != .completed {
            if case .group(let rawChatID) = task.target {
                let trimmed = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
                if FeishuScheduleTarget.isValidGroupChatID(trimmed) {
                    result.insert(trimmed)
                }
            }
        }
        return result
    }

    /// Returns `true` when `chatID` is reserved as a dedicated scheduled-task group.
    static func isScheduleDedicatedGroup(
        chatID: String,
        defaultTarget: FeishuScheduleTarget,
        tasks: [FeishuScheduledTask]
    ) -> Bool {
        let trimmed = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FeishuScheduleTarget.isValidGroupChatID(trimmed) else { return false }
        return dedicatedScheduleGroupIDs(defaultTarget: defaultTarget, tasks: tasks).contains(trimmed)
    }

    static func sessionBoundGroupRejectionMessage(chatID: String) -> String {
        L(
            format: "Group %@ is already bound to a regular session and cannot be used as a scheduled task target. Unbind or close its session first, or use a dedicated group.",
            chatID
        )
    }

    static func sessionBoundGroupExecutionRejectionMessage(chatID: String) -> String {
        L(
            format: "Group %@ is already bound to a regular session and cannot be used for scheduled task delivery. Please change this task's target to Direct Message or another dedicated group.",
            chatID
        )
    }

    static var dedicatedScheduleGroupRejectionMessage: String {
        L("This group is dedicated to scheduled tasks and cannot be used for regular sessions. Reply inside a scheduled task's topic to continue that session, or use another group.")
    }
}
