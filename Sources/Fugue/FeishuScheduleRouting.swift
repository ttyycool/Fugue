import Foundation

/// Which group chats are reserved for scheduled tasks.
enum FeishuScheduleRouting {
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

    static var dedicatedScheduleGroupRejectionMessage: String {
        L("This group is dedicated to scheduled tasks and cannot be used for regular sessions. Reply inside a scheduled task's topic to continue that session, or use another group.")
    }
}
