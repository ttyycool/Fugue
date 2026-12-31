import Foundation
import FugueControlProtocol

// MARK: - Pure Presentation & Preview Helpers

enum FeishuScheduleTitlePreviewResult: Equatable, Sendable {
    case preview(String, usesDefault: Bool)
    case error(String)
}

enum FeishuScheduleDisplayHelpers {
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
            return .error(FeishuScheduleInputError.emptyTitleTemplate.localizedDescription)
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
}

/// The trigger fields of the task form, as typed: the title preview needs the next run they give.
struct FeishuScheduleFormDraft: Equatable, Sendable {
    enum TriggerKind: String, CaseIterable, Identifiable, Sendable {
        case cron
        case once
        case interval

        var id: String { rawValue }
    }

    enum DraftError: LocalizedError, Equatable, Sendable {
        case invalidInterval
        case invalidOnceDate

        var errorDescription: String? {
            switch self {
            case .invalidInterval:
                return L("Interval must be a positive integer number of minutes.")
            case .invalidOnceDate:
                return L("One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601).")
            }
        }
    }

    var triggerKind: TriggerKind = .cron
    var triggerExpression: String = "0 9 * * 1-5"
    /// Optional explicit IANA time zone for cron schedules (blank uses global default or system time zone).
    var timeZoneIDText: String = ""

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
                    throw FeishuScheduleInputError.invalidTimeZone(rawTZ)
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
}

enum FeishuScheduleInputError: LocalizedError, Equatable {
    case invalidTimeZone(String)
    case emptyTitleTemplate

    var errorDescription: String? {
        switch self {
        case .invalidTimeZone(let tz):
            return L(format: "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", tz)
        case .emptyTitleTemplate:
            return L("Global default title template cannot be empty.")
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
