import Foundation
import FugueControlProtocol

// MARK: - Localized Labels for Schedule Models

extension FeishuScheduleRunRecord.Outcome {
    /// Localized display label for UI and Feishu `/schedule` cards.
    var localizedLabel: String {
        switch self {
        case .dispatched:
            return L("Started")
        case .completed:
            return L("Completed")
        case .failed:
            return L("Run Failed")
        case .timedOut:
            return L("Timed Out")
        case .interrupted:
            return L("Interrupted")
        case .skippedCalendar:
            return L("Skipped (Calendar)")
        case .skippedPrecondition:
            return L("Skipped (Precondition)")
        case .skippedOverlap:
            return L("Skipped (Overlap)")
        case .missed:
            return L("Missed")
        }
    }
}

extension FeishuScheduleRunRecord.TriggerKind {
    var localizedLabel: String {
        switch self {
        case .scheduled:
            return L("Scheduled")
        case .manual:
            return L("Manual")
        }
    }
}

extension FeishuWorkCalendarAutoUpdateStatus.Outcome {
    var localizedLabel: String {
        switch self {
        case .neverChecked:
            return L("Never checked")
        case .updated:
            return L("Updated")
        case .upToDate:
            return L("Up to date")
        case .notPublished:
            return L("Not published yet")
        case .disabled:
            return L("Disabled")
        case .validationFailed:
            return L("Validation failed")
        case .failed:
            return L("Check failed")
        }
    }
}

// MARK: - Pure Presentation & Preview Helpers

enum FeishuScheduleTitlePreviewResult: Equatable, Sendable {
    case preview(String, usesDefault: Bool)
    case error(String)
}

struct FeishuScheduleTaskStatusPresentation: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case active
        case paused
        case completed
        case expired
    }

    var label: String
    var tone: Tone
    var calendarExpired: Bool
}

struct FeishuScheduleDeleteConfirmation: Equatable, Sendable {
    var title: String
    var message: String
    var confirmLabel: String
    var cancelLabel: String
}

struct FeishuScheduleTaskMetadataLine: Equatable, Sendable {
    var schedulePart: String
    var targetPart: String

    var combinedText: String {
        "\(schedulePart) · \(targetPart)"
    }
}

struct FeishuScheduleTaskTimingLine: Equatable, Sendable {
    var nextPart: String
    var lastPart: String
    var lastOutcome: FeishuScheduleRunRecord.Outcome?

    var combinedText: String {
        "\(nextPart) · \(lastPart)"
    }
}

enum FeishuScheduleGroupChatResolution: Equatable, Sendable {
    case empty
    case matched(name: String)
    case notFound

    var captionText: String? {
        switch self {
        case .empty:
            return nil
        case .matched(let name):
            return L(format: "Group: %@", name)
        case .notFound:
            return L("Not found in discovered groups")
        }
    }
}

enum FeishuScheduleDisplayHelpers {
    static let maxCardPromptCharacters = 1500

    static func abbreviateChatID(_ chatID: String) -> String {
        let trimmed = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 16 else { return trimmed }
        return "\(trimmed.prefix(10))…\(trimmed.suffix(4))"
    }

    static func formatHours(_ hours: Double) -> String {
        if hours.rounded() == hours {
            return String(Int(hours))
        }
        return String(format: "%g", hours)
    }

    /// Formats a schedule target for compact task list rows and Feishu cards:
    /// direct message, group name (or abbreviated `oc_…`), or inherit default.
    static func targetDisplayText(
        target: FeishuScheduleTarget,
        defaultTarget: FeishuScheduleTarget,
        discoveredChats: [FeishuDiscoveredChat] = [],
        includeResolvedForInherit: Bool = true
    ) -> String {
        switch target {
        case .direct:
            return L("Direct Message")
        case .group(let chatID):
            return groupDisplayName(chatID: chatID, discoveredChats: discoveredChats)
        case .inherit:
            guard includeResolvedForInherit else {
                return L("Inherit Default")
            }
            let effective = target.resolved(defaultTarget: defaultTarget)
            let resolvedLabel = targetDisplayText(
                target: effective,
                defaultTarget: defaultTarget,
                discoveredChats: discoveredChats,
                includeResolvedForInherit: false
            )
            return L(format: "Inherit Default (%@)", resolvedLabel)
        }
    }

    static func groupDisplayName(
        chatID: String,
        discoveredChats: [FeishuDiscoveredChat],
        includeFullIDWithName: Bool = false
    ) -> String {
        let cleanID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let matched = discoveredChats.first(where: { $0.id == cleanID }) {
            let trimmedName = matched.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                return includeFullIDWithName ? "\(trimmedName) (\(cleanID))" : trimmedName
            }
        }
        return includeFullIDWithName ? cleanID : abbreviateChatID(cleanID)
    }

    /// Resolves a manual/selected group chat ID against discovered bot chats for display under group combo fields.
    static func resolveGroupChat(
        chatID: String,
        discoveredChats: [FeishuDiscoveredChat]
    ) -> FeishuScheduleGroupChatResolution {
        let cleanID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return .empty }
        if let matched = discoveredChats.first(where: {
            $0.id.trimmingCharacters(in: .whitespacesAndNewlines) == cleanID
        }) {
            let trimmedName = matched.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                return .matched(name: trimmedName)
            }
        }
        return .notFound
    }

    /// Builds localized confirmation dialog copy for deleting a scheduled task.
    /// `FeishuScheduleEngine.deleteTask` removes the task (and settles any active run as interrupted)
    /// while retaining past run records in `feishu-schedule-runs.json`.
    static func deleteConfirmation(for task: FeishuScheduledTask) -> FeishuScheduleDeleteConfirmation {
        deleteConfirmation(taskName: task.name)
    }

    static func deleteConfirmation(taskName: String) -> FeishuScheduleDeleteConfirmation {
        let displayName = taskName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? L("Untitled Task")
        return FeishuScheduleDeleteConfirmation(
            title: L(format: "Delete scheduled task “%@”?", displayName),
            message: L("This scheduled task will be removed and will no longer run. Existing run history is kept."),
            confirmLabel: L("Delete"),
            cancelLabel: L("Cancel")
        )
    }

    /// Builds the wrappable metadata line (`trigger · tz · cal · Target: ...`) for a task list row.
    static func taskMetadataLine(
        task: FeishuScheduledTask,
        runtimeTimeZoneID: String,
        defaultTarget: FeishuScheduleTarget,
        discoveredChats: [FeishuDiscoveredChat] = []
    ) -> FeishuScheduleTaskMetadataLine {
        let targetText = targetDisplayText(
            target: task.target,
            defaultTarget: defaultTarget,
            discoveredChats: discoveredChats
        )
        let triggerSummary = task.trigger.displaySummary
        let tzSuffix = triggerSummary.contains("(\(runtimeTimeZoneID))") ? "" : " · \(runtimeTimeZoneID)"
        let calSuffix = task.calendarID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { " · \($0)/\(task.calendarDayType.label)" } ?? ""
        return FeishuScheduleTaskMetadataLine(
            schedulePart: "\(triggerSummary)\(tzSuffix)\(calSuffix)",
            targetPart: "\(L("Target")): \(targetText)"
        )
    }

    /// Builds the wrappable timing line (`Next: ... · Last: ...`) for a task list row.
    static func taskTimingLine(task: FeishuScheduledTask) -> FeishuScheduleTaskTimingLine {
        let nextText = task.nextRunAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("None")
        let lastPart: String
        if let outcome = task.lastRunOutcome {
            let lastTS = task.lastRunAt.map { " (\(FeishuScheduleTrigger.formatLocalTimestamp($0)))" } ?? ""
            lastPart = "\(L("Last")): \(outcome.localizedLabel)\(lastTS)"
        } else {
            lastPart = "\(L("Last")): \(L("Never"))"
        }
        return FeishuScheduleTaskTimingLine(
            nextPart: "\(L("Next")): \(nextText)",
            lastPart: lastPart,
            lastOutcome: task.lastRunOutcome
        )
    }

    /// Filters discovered bot chats down to valid `oc_` group chats that are NOT bound to regular sessions.
    static func eligibleScheduleGroups(
        discoveredChats: [FeishuDiscoveredChat],
        groupBindings: [String: FeishuGroupBinding],
        boundTopics: [UUID: FeishuTopicBinding],
        exitedRootMessageIDs: Set<String> = []
    ) -> [FeishuDiscoveredChat] {
        eligibleScheduleGroups(discoveredChats: discoveredChats) { chatID in
            FeishuScheduleRouting.isSessionBoundGroup(
                chatID: chatID,
                groupBindings: groupBindings,
                boundTopics: boundTopics,
                exitedRootMessageIDs: exitedRootMessageIDs
            )
        }
    }

    static func eligibleScheduleGroups(
        discoveredChats: [FeishuDiscoveredChat],
        isSessionBound: (String) -> Bool
    ) -> [FeishuDiscoveredChat] {
        var seen = Set<String>()
        var result: [FeishuDiscoveredChat] = []
        for chat in discoveredChats {
            let cleanID = chat.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(cleanID) else { continue }
            guard !isSessionBound(cleanID) else { continue }
            guard seen.insert(cleanID).inserted else { continue }
            result.append(FeishuDiscoveredChat(id: cleanID, name: chat.name))
        }
        return result
    }

    /// Concise ledger stats string (e.g. `执行 12 · 完成 11 · 跳过 3 · 失败 1 · 错过 0`).
    static func ledgerSummaryText(_ stats: FeishuScheduleStats) -> String {
        L(
            format: "Runs %d · Done %d · Skipped %d · Failed %d · Missed %d",
            stats.dispatched,
            stats.completed,
            stats.skipped,
            stats.failed,
            stats.missed
        )
    }

    static func consecutiveFailuresText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return L(format: "Consecutive failures: %d", count)
    }

    static func taskStatusPresentation(
        task: FeishuScheduledTask,
        calendarStatus: FeishuScheduleTaskCalendarStatus?
    ) -> FeishuScheduleTaskStatusPresentation {
        let expired = calendarStatus?.isExpired == true
        switch task.state {
        case .active:
            if expired {
                return FeishuScheduleTaskStatusPresentation(
                    label: L("Calendar Expired"),
                    tone: .expired,
                    calendarExpired: true
                )
            }
            return FeishuScheduleTaskStatusPresentation(
                label: L("Enabled"),
                tone: .active,
                calendarExpired: false
            )
        case .paused:
            return FeishuScheduleTaskStatusPresentation(
                label: L("Paused"),
                tone: .paused,
                calendarExpired: expired
            )
        case .completed:
            return FeishuScheduleTaskStatusPresentation(
                label: L("Completed"),
                tone: .completed,
                calendarExpired: false
            )
        }
    }

    /// Computes live next-title preview or validation error for the task Create/Edit form.
    static func titleTemplatePreview(
        rawTemplate: String,
        defaultTemplate: String,
        taskName: String,
        prompt: String,
        trigger: FeishuScheduleTrigger?,
        calendarID: String?,
        calendarDayType: FeishuCalendarDayType,
        agentName: String,
        nextRunNumber: Int = 1,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current,
        localFileURL: URL? = FeishuWorkCalendarRegistry.defaultLocalCalendarsURL,
        autoFileURL: URL? = FeishuWorkCalendarRegistry.defaultAutoCalendarsURL,
        referenceDate: Date = Date(),
        language: AppLanguage? = nil
    ) -> FeishuScheduleTitlePreviewResult {
        let trimmed = rawTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesDefault = trimmed.isEmpty
        let effectiveTemplate = usesDefault ? defaultTemplate : trimmed

        let trimmedName = taskName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName: String
        if !trimmedName.isEmpty {
            effectiveName = trimmedName
        } else if !trimmedPrompt.isEmpty {
            effectiveName = String(trimmedPrompt.prefix(36))
        } else {
            effectiveName = L("Untitled Task")
        }

        let previewDate: Date
        let previewTimeZone: TimeZone
        if let trigger {
            previewTimeZone = trigger.runtimeTimeZone(
                defaultTimeZoneID: defaultTimeZoneID,
                systemTimeZone: systemTimeZone
            ).timeZone
            let normalizedCal = trigger.isOnce
                ? nil
                : calendarID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            previewDate = trigger.nextEligibleRun(
                after: referenceDate,
                calendarID: normalizedCal,
                dayType: calendarDayType,
                localFileURL: localFileURL,
                autoFileURL: autoFileURL,
                defaultTimeZoneID: defaultTimeZoneID,
                systemTimeZone: systemTimeZone
            ).nextRunAt ?? referenceDate
        } else {
            previewDate = referenceDate
            previewTimeZone = defaultTimeZoneID
                .flatMap(FugueScheduleTimeZone.validatedIdentifier)
                .flatMap(TimeZone.init(identifier:))
                ?? systemTimeZone
        }

        let context = FeishuScheduleTitleTemplate.Context(
            taskName: effectiveName,
            scheduledAt: previewDate,
            timeZone: previewTimeZone,
            runNumber: max(1, nextRunNumber),
            agentName: agentName,
            language: language
        )
        do {
            let rendered = try FeishuScheduleTitleTemplate.render(effectiveTemplate, context: context)
            return .preview(rendered, usesDefault: usesDefault)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    /// Computes live preview or validation error for the Global Default title template.
    static func defaultTitleTemplatePreview(
        rawTemplate: String,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current,
        referenceDate: Date = Date(),
        language: AppLanguage? = nil
    ) -> FeishuScheduleTitlePreviewResult {
        let trimmed = rawTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .error(FeishuScheduleEngine.LocalScheduleError.emptyTitleTemplate.localizedDescription)
        }
        let previewTZ = defaultTimeZoneID
            .flatMap(FugueScheduleTimeZone.validatedIdentifier)
            .flatMap(TimeZone.init(identifier:))
            ?? systemTimeZone
        let context = FeishuScheduleTitleTemplate.Context(
            taskName: L("Morning Brief"),
            scheduledAt: referenceDate,
            timeZone: previewTZ,
            runNumber: 1,
            agentName: FeishuLauncherAgent.claude.displayName,
            language: language
        )
        do {
            let rendered = try FeishuScheduleTitleTemplate.render(trimmed, context: context)
            return .preview(rendered, usesDefault: false)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    static func calendarAutoUpdateSummary(_ status: FeishuWorkCalendarAutoUpdateStatus) -> String {
        let coverage = status.currentCoverageEnd?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "-"
        let lastChecked = status.lastCheckedAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("Never")
        return L(
            format: "Coverage through %@ · Last check: %@ (%@)",
            coverage,
            lastChecked,
            status.outcome.localizedLabel
        )
    }

    /// Returns `status.detail` only when it adds information beyond `calendarAutoUpdateSummary(_:)`
    /// (for example errors, newly updated years, unpublished years, or extra notices such as expiry reminders).
    /// Suppresses boilerplate text that only repeats coverage dates or disabled status.
    static func calendarAutoUpdateDetailToDisplay(_ status: FeishuWorkCalendarAutoUpdateStatus) -> String? {
        let trimmed = status.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if status.outcome.isError || !status.updatedYears.isEmpty || !status.pendingYears.isEmpty {
            return trimmed
        }

        switch status.outcome {
        case .failed, .validationFailed, .updated, .notPublished:
            return trimmed
        case .upToDate, .neverChecked:
            return isRedundantCalendarCoverageDetail(trimmed, coverageEnd: status.currentCoverageEnd)
                ? nil
                : trimmed
        case .disabled:
            return (isRedundantCalendarDisabledDetail(trimmed)
                || isRedundantCalendarCoverageDetail(trimmed, coverageEnd: status.currentCoverageEnd))
                ? nil
                : trimmed
        }
    }

    private static func isRedundantCalendarCoverageDetail(_ trimmedDetail: String, coverageEnd: String?) -> Bool {
        let normalized = trimmedDetail.trimmingCharacters(in: CharacterSet(charactersIn: ".。 "))
        let prefixes = [
            "CN work calendar already covers through ",
            "Coverage through ",
            "中国法定工作日历已覆盖至 ",
            "已覆盖至 ",
            "覆盖至 "
        ]
        for prefix in prefixes where normalized.hasPrefix(prefix) {
            let remainder = String(normalized.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let coverageEnd = coverageEnd?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
               remainder == coverageEnd {
                return true
            }
            if FeishuWorkCalendarDefinition.isValidISODate(remainder) {
                return true
            }
        }
        return false
    }

    private static func isRedundantCalendarDisabledDetail(_ trimmedDetail: String) -> Bool {
        let normalized = trimmedDetail.trimmingCharacters(in: CharacterSet(charactersIn: ".。 "))
        let boilerplate = [
            "Automatic work calendar updates are disabled",
            "工作日历自动更新已关闭",
            L("Automatic work calendar updates are disabled.").trimmingCharacters(in: CharacterSet(charactersIn: ".。 "))
        ]
        return boilerplate.contains(normalized)
    }

    /// Truncates long task prompts for Feishu `/schedule show` cards while reporting the total character count.
    static func truncatedPromptForCard(
        _ prompt: String,
        maxCharacters: Int = maxCardPromptCharacters
    ) -> (text: String, isTruncated: Bool, totalCount: Int) {
        let limit = max(1, maxCharacters)
        let total = prompt.count
        guard total > limit else {
            return (prompt, false, total)
        }
        return (String(prompt.prefix(limit)), true, total)
    }

    /// Produces a backtick fence longer than any consecutive backtick run in `content`.
    static func markdownCodeFence(for content: String) -> String {
        var maxRun = 0
        var current = 0
        for ch in content {
            if ch == "`" {
                current += 1
                if current > maxRun { maxRun = current }
            } else {
                current = 0
            }
        }
        return String(repeating: "`", count: max(3, maxRun + 1))
    }
}

// MARK: - Task Form Draft & Conversion

struct FeishuScheduleTaskCreateInput: Equatable, Sendable {
    var name: String
    var trigger: FeishuScheduleTrigger
    var calendarID: String?
    var calendarDayType: FeishuCalendarDayType
    var agent: FeishuLauncherAgent
    var model: String?
    var effort: String?
    var workingDirectory: String
    var prompt: String
    var target: FeishuScheduleTarget
    var deliveryMode: FeishuScheduledTask.DeliveryMode
    var titleTemplate: String?
    var precondition: FeishuSchedulePrecondition?
    var silent: Bool
    var missedAlert: Bool = true
    var tabIdleCloseHours: Double?
}

struct FeishuScheduleFormDraft: Equatable, Identifiable, Sendable {
    enum TriggerKind: String, CaseIterable, Identifiable, Sendable {
        case cron
        case once
        case interval

        var id: String { rawValue }

        var label: String {
            switch self {
            case .cron: return L("Cron")
            case .once: return L("One-shot")
            case .interval: return L("Interval")
            }
        }

        var expressionPlaceholder: String {
            switch self {
            case .cron: return "0 9 * * 1-5"
            case .once: return "2026-12-15 09:00"
            case .interval: return "60"
            }
        }
    }

    enum TargetMode: String, CaseIterable, Identifiable, Sendable {
        case inherit
        case direct
        case group

        var id: String { rawValue }

        var label: String {
            switch self {
            case .inherit: return L("Inherit Default")
            case .direct: return L("Direct Message")
            case .group: return L("Dedicated Group")
            }
        }
    }

    enum DraftError: LocalizedError, Equatable, Sendable {
        case invalidInterval
        case invalidOnceDate
        case invalidTabIdleCloseHours

        var errorDescription: String? {
            switch self {
            case .invalidInterval:
                return L("Interval must be a positive integer number of minutes.")
            case .invalidOnceDate:
                return L("One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601).")
            case .invalidTabIdleCloseHours:
                return FeishuScheduleEngine.LocalScheduleError.invalidTabIdleCloseHours.localizedDescription
            }
        }
    }

    var id: String
    var editingTaskID: String?
    var originalTask: FeishuScheduledTask?

    var name: String
    var triggerKind: TriggerKind
    var triggerExpression: String
    /// Optional explicit IANA time zone for cron schedules (blank uses global default or system time zone).
    var timeZoneIDText: String
    var calendarID: String
    var calendarDayType: FeishuCalendarDayType
    var deliveryMode: FeishuScheduledTask.DeliveryMode
    var agent: FeishuLauncherAgent
    var model: String
    var effort: String
    var workingDirectory: String
    var prompt: String
    var targetMode: TargetMode
    var targetGroupChatID: String
    var titleTemplate: String
    var preconditionEnabled: Bool
    var preconditionScript: String
    var silent: Bool
    var missedAlert: Bool
    var tabIdleCloseHoursText: String

    var isEditing: Bool { editingTaskID != nil }

    static func newTask(defaultAgent: FeishuLauncherAgent = .claude) -> FeishuScheduleFormDraft {
        FeishuScheduleFormDraft(
            id: "new-\(UUID().uuidString)",
            editingTaskID: nil,
            originalTask: nil,
            name: "",
            triggerKind: .cron,
            triggerExpression: "0 9 * * 1-5",
            timeZoneIDText: "",
            calendarID: FeishuWorkCalendarRegistry.chinaCalendarID,
            calendarDayType: .workday,
            deliveryMode: .launchAgent,
            agent: defaultAgent,
            model: "",
            effort: "",
            workingDirectory: "~",
            prompt: "",
            targetMode: .inherit,
            targetGroupChatID: "",
            titleTemplate: "",
            preconditionEnabled: false,
            preconditionScript: "",
            silent: false,
            missedAlert: true,
            tabIdleCloseHoursText: ""
        )
    }

    static func editing(_ task: FeishuScheduledTask) -> FeishuScheduleFormDraft {
        let kind: TriggerKind
        let expr: String
        let cronTZ: String
        switch task.trigger {
        case .cron(let expression, let tzID):
            kind = .cron
            expr = expression
            cronTZ = tzID ?? ""
        case .once(let date):
            kind = .once
            expr = Self.formatOnceForInput(date)
            cronTZ = ""
        case .interval(let minutes):
            kind = .interval
            expr = String(minutes)
            cronTZ = ""
        }

        let targetMode: TargetMode
        let groupID: String
        switch task.target {
        case .inherit:
            targetMode = .inherit
            groupID = ""
        case .direct:
            targetMode = .direct
            groupID = ""
        case .group(let chatID):
            targetMode = .group
            groupID = chatID
        }

        return FeishuScheduleFormDraft(
            id: "edit-\(task.id)",
            editingTaskID: task.id,
            originalTask: task,
            name: task.name,
            triggerKind: kind,
            triggerExpression: expr,
            timeZoneIDText: cronTZ,
            calendarID: task.calendarID ?? "",
            calendarDayType: task.calendarDayType,
            deliveryMode: task.deliveryMode,
            agent: task.agent,
            model: task.model ?? "",
            effort: task.effort ?? "",
            workingDirectory: task.workingDirectory,
            prompt: task.prompt,
            targetMode: targetMode,
            targetGroupChatID: groupID,
            titleTemplate: task.titleTemplate ?? "",
            preconditionEnabled: task.precondition?.enabled ?? false,
            preconditionScript: task.precondition?.script ?? "",
            silent: task.silent,
            missedAlert: task.missedAlert,
            tabIdleCloseHoursText: task.tabIdleCloseHours.map(FeishuScheduleDisplayHelpers.formatHours) ?? ""
        )
    }

    static func formatOnceForInput(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let seconds = cal.component(.second, from: date)
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = seconds == 0 ? "yyyy-MM-dd HH:mm" : "yyyy-MM-dd HH:mm:ss"
        return df.string(from: date)
    }

    func buildTrigger(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) throws -> FeishuScheduleTrigger {
        let trimmed = triggerExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        switch triggerKind {
        case .cron:
            let rawTZ = timeZoneIDText.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTZ: String
            if !rawTZ.isEmpty {
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw FeishuScheduleEngine.LocalScheduleError.invalidTimeZone(rawTZ)
                }
                resolvedTZ = validTZ
            } else {
                resolvedTZ = defaultTimeZoneID.flatMap(FugueScheduleTimeZone.validatedIdentifier)
                    ?? systemTimeZone.identifier
            }
            let trigger = FeishuScheduleTrigger.cron(expression: trimmed, timeZoneID: resolvedTZ)
            try trigger.validate()
            return trigger
        case .interval:
            guard let mins = Int(trimmed), mins > 0 else {
                throw DraftError.invalidInterval
            }
            let trigger = FeishuScheduleTrigger.interval(minutes: mins)
            try trigger.validate()
            return trigger
        case .once:
            guard let date = FeishuScheduleTrigger.parseOnceDate(trimmed) else {
                throw DraftError.invalidOnceDate
            }
            return .once(at: date)
        }
    }

    func buildTarget() -> FeishuScheduleTarget {
        switch targetMode {
        case .inherit:
            return .inherit
        case .direct:
            return .direct
        case .group:
            return .group(chatID: targetGroupChatID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func buildPrecondition() throws -> FeishuSchedulePrecondition? {
        let hasScript = !preconditionScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if preconditionEnabled {
            guard hasScript else {
                throw FeishuScheduleEngine.LocalScheduleError.emptyPreconditionScript
            }
            return FeishuSchedulePrecondition(script: preconditionScript, enabled: true)
        }
        if hasScript {
            return FeishuSchedulePrecondition(script: preconditionScript, enabled: false)
        }
        return nil
    }

    func parseTabIdleCloseHours() throws -> Double? {
        let trimmed = tabIdleCloseHoursText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let hours = Double(trimmed), hours.isFinite, hours >= 0 else {
            throw DraftError.invalidTabIdleCloseHours
        }
        return hours
    }

    func buildCreateInput(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) throws -> FeishuScheduleTaskCreateInput {
        let trigger = try buildTrigger(
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        )
        let precondition = try buildPrecondition()
        let idleHours = (deliveryMode == .launchAgent) ? try parseTabIdleCloseHours() : nil
        let effectiveCalendar = (triggerKind == .once)
            ? nil
            : calendarID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanCWD = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "~"

        return FeishuScheduleTaskCreateInput(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            trigger: trigger,
            calendarID: effectiveCalendar,
            calendarDayType: calendarDayType,
            agent: agent,
            model: deliveryMode == .launchAgent ? model.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            effort: deliveryMode == .launchAgent ? effort.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil,
            workingDirectory: cleanCWD,
            prompt: prompt,
            target: buildTarget(),
            deliveryMode: deliveryMode,
            titleTemplate: titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            precondition: precondition,
            silent: deliveryMode == .launchAgent ? silent : false,
            missedAlert: missedAlert,
            tabIdleCloseHours: idleHours
        )
    }

    func buildUpdatePatch(
        against original: FeishuScheduledTask,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) throws -> FeishuScheduledTaskPatch {
        var patch = FeishuScheduledTaskPatch()

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName != original.name {
            patch.name = trimmedName
        }

        let newTrigger = try buildTrigger(
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        )
        if newTrigger != original.trigger {
            patch.trigger = newTrigger
        }

        let effectiveCalID: String? = (triggerKind == .once)
            ? nil
            : calendarID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if effectiveCalID != original.calendarID {
            patch.calendarID = effectiveCalID ?? ""
        }
        if effectiveCalID != nil && calendarDayType != original.calendarDayType {
            patch.calendarDayType = calendarDayType
        }

        if deliveryMode != original.deliveryMode {
            patch.deliveryMode = deliveryMode
        }

        if deliveryMode == .launchAgent {
            if agent != original.agent {
                patch.agent = agent
            }
            let newModel = model.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if newModel != original.model {
                patch.model = newModel ?? ""
            }
            let newEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if newEffort != original.effort {
                patch.effort = newEffort ?? ""
            }
            let newCWD = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "~"
            if newCWD != original.workingDirectory {
                patch.workingDirectory = newCWD
            }
            if silent != original.silent {
                patch.silent = silent
            }
            let newIdleHours = try parseTabIdleCloseHours()
            if newIdleHours != original.tabIdleCloseHours {
                patch.tabIdleCloseHours = newIdleHours.map { .set($0) } ?? .clear
            }
        }

        if missedAlert != original.missedAlert {
            patch.missedAlert = missedAlert
        }

        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanPrompt != original.prompt {
            patch.prompt = prompt
        }

        let newTarget = buildTarget()
        if newTarget != original.target {
            patch.target = newTarget
        }

        let newTemplate = titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if newTemplate != original.titleTemplate {
            patch.titleTemplate = newTemplate ?? ""
        }

        let newPrecondition = try buildPrecondition()
        if newPrecondition != original.precondition {
            if let newPrecondition {
                if let origPre = original.precondition, origPre.script == newPrecondition.script {
                    patch.precondition = .setEnabled(newPrecondition.enabled)
                } else {
                    patch.precondition = .set(script: newPrecondition.script, enabled: newPrecondition.enabled)
                }
            } else {
                patch.precondition = .clear
            }
        }

        return patch
    }
}

// MARK: - Global Schedule Defaults Draft

struct FeishuScheduleDefaultsUpdateInput: Equatable, Sendable {
    var target: FeishuScheduleTarget
    var titleTemplate: String
    /// Validated IANA time zone identifier, or `nil` for system time zone.
    var timeZone: String?
    var tabIdleCloseHours: Double
    var maxRunHours: Double
    var failureAlertThreshold: Int
    var useDedicatedWorkspace: Bool
    var workspaceName: String
}

struct FeishuScheduleDefaultsDraft: Equatable, Sendable {
    enum DefaultTargetMode: String, CaseIterable, Identifiable, Sendable {
        case direct
        case group

        var id: String { rawValue }

        var label: String {
            switch self {
            case .direct: return L("Direct Message")
            case .group: return L("Dedicated Group")
            }
        }
    }

    var targetMode: DefaultTargetMode
    var targetGroupChatID: String
    var titleTemplate: String
    var defaultTimeZoneText: String
    var tabIdleCloseHoursText: String
    var maxRunHoursText: String
    var failureAlertThresholdText: String
    var useDedicatedWorkspace: Bool
    var workspaceName: String

    init(preferences: FeishuBridgePreferences) {
        switch preferences.scheduleDefaultTarget {
        case .group(let chatID):
            self.targetMode = .group
            self.targetGroupChatID = chatID
        case .direct, .inherit:
            self.targetMode = .direct
            self.targetGroupChatID = ""
        }
        self.titleTemplate = preferences.scheduleDefaultTitleTemplate
        self.defaultTimeZoneText = preferences.scheduleDefaultTimeZone ?? ""
        self.tabIdleCloseHoursText = FeishuScheduleDisplayHelpers.formatHours(preferences.scheduleTabIdleCloseHours)
        self.maxRunHoursText = FeishuScheduleDisplayHelpers.formatHours(preferences.scheduleMaxRunHours)
        self.failureAlertThresholdText = String(preferences.scheduleFailureAlertThreshold)
        self.useDedicatedWorkspace = preferences.scheduleUseDedicatedWorkspace
        self.workspaceName = preferences.resolvedScheduleWorkspaceName
    }

    func buildTarget() -> FeishuScheduleTarget {
        switch targetMode {
        case .direct:
            return .direct
        case .group:
            return .group(chatID: targetGroupChatID.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func isDirty(comparedTo preferences: FeishuBridgePreferences) -> Bool {
        let saved = FeishuScheduleDefaultsDraft(preferences: preferences)
        let trimmedWorkspaceName = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveWorkspaceName = trimmedWorkspaceName.isEmpty
            ? FeishuBridgePreferences.defaultScheduleWorkspaceName
            : trimmedWorkspaceName
        return targetMode != saved.targetMode
            || targetGroupChatID.trimmingCharacters(in: .whitespacesAndNewlines) != saved.targetGroupChatID
            || titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines) != saved.titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            || defaultTimeZoneText.trimmingCharacters(in: .whitespacesAndNewlines) != saved.defaultTimeZoneText
            || tabIdleCloseHoursText.trimmingCharacters(in: .whitespacesAndNewlines) != saved.tabIdleCloseHoursText
            || maxRunHoursText.trimmingCharacters(in: .whitespacesAndNewlines) != saved.maxRunHoursText
            || failureAlertThresholdText.trimmingCharacters(in: .whitespacesAndNewlines) != saved.failureAlertThresholdText
            || useDedicatedWorkspace != saved.useDedicatedWorkspace
            || effectiveWorkspaceName != saved.workspaceName
    }

    func buildUpdateInput() throws -> FeishuScheduleDefaultsUpdateInput {
        let target = buildTarget()
        if case .group(let chatID) = target, !FeishuScheduleTarget.isValidGroupChatID(chatID) {
            throw FeishuScheduleEngine.LocalScheduleError.invalidGroupTarget(chatID)
        }
        let trimmedTemplate = titleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTemplate.isEmpty else {
            throw FeishuScheduleEngine.LocalScheduleError.emptyTitleTemplate
        }
        try FeishuScheduleTitleTemplate.validate(trimmedTemplate)

        let rawTZ = defaultTimeZoneText.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedTimeZone: String?
        if rawTZ.isEmpty || rawTZ.lowercased() == "system" {
            validatedTimeZone = nil
        } else {
            guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                throw FeishuScheduleEngine.LocalScheduleError.invalidTimeZone(rawTZ)
            }
            validatedTimeZone = validTZ
        }

        let rawIdle = tabIdleCloseHoursText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let idleHours = Double(rawIdle), idleHours.isFinite, idleHours >= 0 else {
            throw FeishuScheduleEngine.LocalScheduleError.invalidTabIdleCloseHours
        }

        let rawMaxRun = maxRunHoursText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let maxRunHours = Double(rawMaxRun), maxRunHours.isFinite, maxRunHours > 0 else {
            throw FeishuScheduleEngine.LocalScheduleError.invalidMaxRunHours
        }

        let rawThreshold = failureAlertThresholdText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let threshold = Int(rawThreshold), threshold >= 1 else {
            throw FeishuScheduleEngine.LocalScheduleError.invalidFailureAlertThreshold
        }

        let validatedWorkspaceName = try FeishuBridgePreferences.validateScheduleWorkspaceName(workspaceName)

        return FeishuScheduleDefaultsUpdateInput(
            target: target,
            titleTemplate: trimmedTemplate,
            timeZone: validatedTimeZone,
            tabIdleCloseHours: idleHours,
            maxRunHours: maxRunHours,
            failureAlertThreshold: threshold,
            useDedicatedWorkspace: useDedicatedWorkspace,
            workspaceName: validatedWorkspaceName
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
