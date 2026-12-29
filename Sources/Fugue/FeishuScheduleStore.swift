import Foundation
import FugueCodingAgents
import FugueControlProtocol
import FugueFoundation
import os

// MARK: - Scheduled Task & Run Record Models

enum FeishuScheduleTarget: Equatable, Hashable, Codable, Sendable {
    /// Inherit the global default schedule target from `FeishuBridgePreferences.scheduleDefaultTarget`.
    case inherit
    /// Direct message conversation between the bot and the paired owner.
    case direct
    /// Dedicated Feishu group chat whose `chatID` starts with `oc_`.
    case group(chatID: String)

    static func isValidGroupChatID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("oc_"), trimmed.count > 3 else { return false }
        return !trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    static func parse(_ raw: String, allowInherit: Bool = true) -> FeishuScheduleTarget? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "inherit":
            return allowInherit ? .inherit : nil
        case "dm", "direct":
            return .direct
        default:
            guard isValidGroupChatID(trimmed) else { return nil }
            return .group(chatID: trimmed)
        }
    }

    /// Migrates legacy `targetChatID` values stored by older Fugue versions:
    /// `oc_...` -> `.group(chatID)`, while `ou_...` or empty -> `.inherit`.
    static func migratedFromLegacyTargetChatID(_ legacy: String?) -> FeishuScheduleTarget {
        let trimmed = legacy?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if isValidGroupChatID(trimmed) {
            return .group(chatID: trimmed)
        }
        return .inherit
    }

    var jsonValue: String {
        switch self {
        case .inherit: return "inherit"
        case .direct: return "direct"
        case .group(let chatID): return chatID
        }
    }

    var isValidDefaultTarget: Bool {
        self != .inherit
    }

    func resolved(defaultTarget: FeishuScheduleTarget) -> FeishuScheduleTarget {
        switch self {
        case .inherit:
            return defaultTarget.isValidDefaultTarget ? defaultTarget : .direct
        case .direct, .group:
            return self
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = Self.parse(raw, allowInherit: true) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid FeishuScheduleTarget value: '\(raw)'"
            )
        }
        self = parsed
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(jsonValue)
    }
}

struct FeishuSchedulePrecondition: Codable, Equatable, Sendable {
    static let maxScriptBytes = 64 * 1024

    var script: String
    var enabled: Bool = true

    init(script: String, enabled: Bool = true) {
        self.script = script
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case script
        case enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.script = try container.decode(String.self, forKey: .script)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

struct FeishuScheduledTaskPatch: Equatable, Sendable {
    enum PreconditionPatch: Equatable, Sendable {
        case set(script: String, enabled: Bool?)
        case clear
        case setEnabled(Bool)
    }

    enum OptionalDoublePatch: Equatable, Sendable {
        case set(Double)
        case clear
    }

    var name: String? = nil
    var trigger: FeishuScheduleTrigger? = nil
    /// Explicit cron time zone override (IANA name).
    /// With `trigger == nil`, updates only an existing cron task's time zone.
    var timeZoneID: String? = nil
    /// Pass `"none"` or `""` to clear the bound work calendar.
    var calendarID: String? = nil
    var calendarDayType: FeishuCalendarDayType? = nil
    var agent: FeishuLauncherAgent? = nil
    /// Pass `""` to clear the model override.
    var model: String? = nil
    /// Pass `""` to clear the effort override.
    var effort: String? = nil
    var workingDirectory: String? = nil
    var prompt: String? = nil
    var deliveryMode: FeishuScheduledTask.DeliveryMode? = nil
    var target: FeishuScheduleTarget? = nil
    /// Pass `""` to clear the title template and fall back to the global default.
    var titleTemplate: String? = nil
    var precondition: PreconditionPatch? = nil
    var silent: Bool? = nil
    var missedAlert: Bool? = nil
    /// `nil` leaves unchanged; `.set(hours)` sets an override (0 disables auto-close); `.clear` reverts to global default.
    var tabIdleCloseHours: OptionalDoublePatch? = nil

    var isEmpty: Bool {
        name == nil
            && trigger == nil
            && timeZoneID == nil
            && calendarID == nil
            && calendarDayType == nil
            && agent == nil
            && model == nil
            && effort == nil
            && workingDirectory == nil
            && prompt == nil
            && deliveryMode == nil
            && target == nil
            && titleTemplate == nil
            && precondition == nil
            && silent == nil
            && missedAlert == nil
            && tabIdleCloseHours == nil
    }
}

struct FeishuScheduleStats: Codable, Equatable, Sendable {
    var dispatched: Int = 0
    var completed: Int = 0
    var skipped: Int = 0
    var failed: Int = 0
    var missed: Int = 0
    var consecutiveFailures: Int = 0
    var lastMissedAt: Date? = nil
    var failureAlertSentAt: Date? = nil
    var calendarOutOfCoverageAlertSentAt: Date? = nil

    static let empty = FeishuScheduleStats()

    init(
        dispatched: Int = 0,
        completed: Int = 0,
        skipped: Int = 0,
        failed: Int = 0,
        missed: Int = 0,
        consecutiveFailures: Int = 0,
        lastMissedAt: Date? = nil,
        failureAlertSentAt: Date? = nil,
        calendarOutOfCoverageAlertSentAt: Date? = nil
    ) {
        self.dispatched = max(0, dispatched)
        self.completed = max(0, completed)
        self.skipped = max(0, skipped)
        self.failed = max(0, failed)
        self.missed = max(0, missed)
        self.consecutiveFailures = max(0, consecutiveFailures)
        self.lastMissedAt = lastMissedAt
        self.failureAlertSentAt = failureAlertSentAt
        self.calendarOutOfCoverageAlertSentAt = calendarOutOfCoverageAlertSentAt
    }

    private enum CodingKeys: String, CodingKey {
        case dispatched
        case completed
        case skipped
        case failed
        case missed
        case consecutiveFailures
        case lastMissedAt
        case failureAlertSentAt
        case calendarOutOfCoverageAlertSentAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.dispatched = max(0, (try? container.decodeIfPresent(Int.self, forKey: .dispatched)) ?? 0)
        self.completed = max(0, (try? container.decodeIfPresent(Int.self, forKey: .completed)) ?? 0)
        self.skipped = max(0, (try? container.decodeIfPresent(Int.self, forKey: .skipped)) ?? 0)
        self.failed = max(0, (try? container.decodeIfPresent(Int.self, forKey: .failed)) ?? 0)
        self.missed = max(0, (try? container.decodeIfPresent(Int.self, forKey: .missed)) ?? 0)
        self.consecutiveFailures = max(0, (try? container.decodeIfPresent(Int.self, forKey: .consecutiveFailures)) ?? 0)
        self.lastMissedAt = try? container.decodeIfPresent(Date.self, forKey: .lastMissedAt)
        self.failureAlertSentAt = try? container.decodeIfPresent(Date.self, forKey: .failureAlertSentAt)
        self.calendarOutOfCoverageAlertSentAt = try? container.decodeIfPresent(Date.self, forKey: .calendarOutOfCoverageAlertSentAt)
    }

    func jsonObject() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var dict: [String: Any] = [
            "dispatched": dispatched,
            "completed": completed,
            "skipped": skipped,
            "failed": failed,
            "missed": missed,
            "consecutive_failures": consecutiveFailures
        ]
        if let lastMissedAt { dict["last_missed_at"] = iso.string(from: lastMissedAt) }
        if let failureAlertSentAt { dict["failure_alert_sent_at"] = iso.string(from: failureAlertSentAt) }
        if let calendarOutOfCoverageAlertSentAt {
            dict["calendar_out_of_coverage_alert_sent_at"] = iso.string(from: calendarOutOfCoverageAlertSentAt)
        }
        return dict
    }
}

struct FeishuScheduledTask: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Equatable, Sendable {
        case active
        case paused
        case completed
    }

    enum DeliveryMode: String, CaseIterable, Codable, Identifiable, Sendable {
        /// Launches a coding agent tab in Fugue and streams its run to Feishu.
        case launchAgent
        /// Posts a Feishu Card 2.0 notification directly without spawning a coding agent.
        case notifyOnly

        var id: String { rawValue }

        var label: String {
            switch self {
            case .launchAgent: return L("Launch Agent Session")
            case .notifyOnly: return L("Reminder Card Only")
            }
        }
    }

    var id: String
    var name: String
    var state: State = .active
    var trigger: FeishuScheduleTrigger
    /// Optional work calendar ID (e.g. `"cn"` for China Statutory Work Calendar).
    var calendarID: String? = nil
    var calendarDayType: FeishuCalendarDayType = .workday
    var agent: FeishuLauncherAgent = .claude
    var model: String? = nil
    var effort: String? = nil
    var workingDirectory: String = "~"
    var prompt: String
    /// Where scheduled task results are posted (`.inherit`, `.direct`, or `.group(chatID:)`).
    var target: FeishuScheduleTarget = .inherit
    var deliveryMode: DeliveryMode = .launchAgent
    /// Optional topic title template; `nil` uses `FeishuBridgePreferences.scheduleDefaultTitleTemplate`.
    var titleTemplate: String? = nil
    /// Optional inline precondition script (stored UTF-8, <= 64 KiB).
    var precondition: FeishuSchedulePrecondition? = nil
    /// When true, suppresses noisy startup/status messages (execution behavior wired in later stages).
    var silent: Bool = false
    /// When true, sends a top-level Feishu alert card when a scheduled occurrence is marked missed.
    var missedAlert: Bool = true
    /// Optional idle tab auto-close override in hours (`nil` = global default, `0` = disabled).
    var tabIdleCloseHours: Double? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var lastRunAt: Date? = nil
    var lastRunOutcome: FeishuScheduleRunRecord.Outcome? = nil
    var lastRunSummary: String? = nil
    var nextRunAt: Date? = nil
    var stats: FeishuScheduleStats = .empty

    /// Read-only compatibility accessor for legacy callers; new code should use `target`.
    var targetChatID: String? {
        if case .group(let chatID) = target {
            return chatID
        }
        return nil
    }

    var isEnabled: Bool { state == .active }

    var shortID: String {
        String(id.prefix(8))
    }

    init(
        id: String,
        name: String,
        state: State = .active,
        trigger: FeishuScheduleTrigger,
        calendarID: String? = nil,
        calendarDayType: FeishuCalendarDayType = .workday,
        agent: FeishuLauncherAgent = .claude,
        model: String? = nil,
        effort: String? = nil,
        workingDirectory: String = "~",
        prompt: String,
        target: FeishuScheduleTarget = .inherit,
        deliveryMode: DeliveryMode = .launchAgent,
        titleTemplate: String? = nil,
        precondition: FeishuSchedulePrecondition? = nil,
        silent: Bool = false,
        missedAlert: Bool = true,
        tabIdleCloseHours: Double? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastRunAt: Date? = nil,
        lastRunOutcome: FeishuScheduleRunRecord.Outcome? = nil,
        lastRunSummary: String? = nil,
        nextRunAt: Date? = nil,
        stats: FeishuScheduleStats = .empty
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.trigger = trigger
        self.calendarID = calendarID
        self.calendarDayType = calendarDayType
        self.agent = agent
        self.model = model
        self.effort = effort
        self.workingDirectory = workingDirectory
        self.prompt = prompt
        self.target = target
        self.deliveryMode = deliveryMode
        self.titleTemplate = titleTemplate
        self.precondition = precondition
        self.silent = silent
        self.missedAlert = missedAlert
        self.tabIdleCloseHours = tabIdleCloseHours
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastRunAt = lastRunAt
        self.lastRunOutcome = lastRunOutcome
        self.lastRunSummary = lastRunSummary
        self.nextRunAt = nextRunAt
        self.stats = stats
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case state
        case trigger
        case calendarID
        case calendarDayType
        case agent
        case model
        case effort
        case workingDirectory
        case prompt
        case target
        case targetChatID
        case deliveryMode
        case titleTemplate
        case precondition
        case silent
        case missedAlert
        case tabIdleCloseHours
        case createdAt
        case updatedAt
        case lastRunAt
        case lastRunOutcome
        case lastRunSummary
        case nextRunAt
        case stats
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.state = try container.decodeIfPresent(State.self, forKey: .state) ?? .active
        self.trigger = try container.decode(FeishuScheduleTrigger.self, forKey: .trigger)
        self.calendarID = try container.decodeIfPresent(String.self, forKey: .calendarID)
        self.calendarDayType = try container.decodeIfPresent(FeishuCalendarDayType.self, forKey: .calendarDayType) ?? .workday
        // A task for an agent Fugue does not start (OpenCode, once supported) is kept, and the
        // tasks saved beside it still read. It is paused, so that no other agent runs its prompt
        // unasked, and loses the model and effort that were that agent's.
        let rawAgent = try container.decodeIfPresent(String.self, forKey: .agent)
        let knownAgent = rawAgent.flatMap(FeishuLauncherAgent.init(rawValue:))
        let unsupported = rawAgent != nil && knownAgent == nil
        self.agent = knownAgent ?? .claude
        self.model = unsupported ? nil : try container.decodeIfPresent(String.self, forKey: .model)
        self.effort = unsupported ? nil : try container.decodeIfPresent(String.self, forKey: .effort)
        if unsupported, state == .active { self.state = .paused }
        self.workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "~"
        self.prompt = try container.decode(String.self, forKey: .prompt)
        if let decodedTarget = try container.decodeIfPresent(FeishuScheduleTarget.self, forKey: .target) {
            self.target = decodedTarget
        } else if let legacyChatID = try container.decodeIfPresent(String.self, forKey: .targetChatID) {
            self.target = FeishuScheduleTarget.migratedFromLegacyTargetChatID(legacyChatID)
        } else {
            self.target = .inherit
        }
        self.deliveryMode = try container.decodeIfPresent(DeliveryMode.self, forKey: .deliveryMode) ?? .launchAgent
        self.titleTemplate = try container.decodeIfPresent(String.self, forKey: .titleTemplate)
        self.precondition = try container.decodeIfPresent(FeishuSchedulePrecondition.self, forKey: .precondition)
        self.silent = try container.decodeIfPresent(Bool.self, forKey: .silent) ?? false
        self.missedAlert = try container.decodeIfPresent(Bool.self, forKey: .missedAlert) ?? true
        if let decodedHours = try container.decodeIfPresent(Double.self, forKey: .tabIdleCloseHours),
           decodedHours.isFinite, decodedHours >= 0 {
            self.tabIdleCloseHours = decodedHours
        } else {
            self.tabIdleCloseHours = nil
        }
        let created = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.createdAt = created
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? created
        self.lastRunAt = try container.decodeIfPresent(Date.self, forKey: .lastRunAt)
        self.lastRunOutcome = try? container.decodeIfPresent(FeishuScheduleRunRecord.Outcome.self, forKey: .lastRunOutcome)
        self.lastRunSummary = try container.decodeIfPresent(String.self, forKey: .lastRunSummary)
        self.nextRunAt = try container.decodeIfPresent(Date.self, forKey: .nextRunAt)
        self.stats = (try? container.decodeIfPresent(FeishuScheduleStats.self, forKey: .stats)) ?? .empty
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(state, forKey: .state)
        try container.encode(trigger, forKey: .trigger)
        try container.encodeIfPresent(calendarID, forKey: .calendarID)
        try container.encode(calendarDayType, forKey: .calendarDayType)
        try container.encode(agent, forKey: .agent)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(effort, forKey: .effort)
        try container.encode(workingDirectory, forKey: .workingDirectory)
        try container.encode(prompt, forKey: .prompt)
        try container.encode(target, forKey: .target)
        try container.encode(deliveryMode, forKey: .deliveryMode)
        try container.encodeIfPresent(titleTemplate, forKey: .titleTemplate)
        try container.encodeIfPresent(precondition, forKey: .precondition)
        try container.encode(silent, forKey: .silent)
        try container.encode(missedAlert, forKey: .missedAlert)
        try container.encodeIfPresent(tabIdleCloseHours, forKey: .tabIdleCloseHours)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try container.encodeIfPresent(lastRunOutcome, forKey: .lastRunOutcome)
        try container.encodeIfPresent(lastRunSummary, forKey: .lastRunSummary)
        try container.encodeIfPresent(nextRunAt, forKey: .nextRunAt)
        try container.encode(stats, forKey: .stats)
    }

    /// Single source of truth for a scheduled task's runtime time zone:
    /// cron trigger time zone -> global default time zone -> system time zone.
    func runtimeTimeZone(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> TimeZone {
        trigger.runtimeTimeZone(
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        ).timeZone
    }

    func runtimeTimeZoneIdentifier(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> String {
        trigger.runtimeTimeZone(
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        ).identifier
    }

    func resolvedTimeZoneSource(defaultTimeZoneID: String? = nil) -> String {
        if case .cron(_, let tzID) = trigger,
           let tzID,
           FugueScheduleTimeZone.validatedIdentifier(tzID) != nil {
            return "task"
        }
        if let defaultTZ = defaultTimeZoneID,
           FugueScheduleTimeZone.validatedIdentifier(defaultTZ) != nil {
            return "default"
        }
        return "system"
    }

    func jsonObject(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var dict: [String: Any] = [
            "id": id,
            "name": name,
            "state": state.rawValue,
            "trigger_kind": trigger.kindLabel,
            "trigger": trigger.displaySummary,
            "time_zone": runtimeTimeZoneIdentifier(
                defaultTimeZoneID: defaultTimeZoneID,
                systemTimeZone: systemTimeZone
            ),
            "calendar_day_type": calendarDayType.rawValue,
            "agent": agent.rawValue,
            "working_directory": workingDirectory,
            "prompt": prompt,
            "target": target.jsonValue,
            "delivery_mode": deliveryMode.rawValue,
            "silent": silent,
            "missed_alert": missedAlert,
            "created_at": iso.string(from: createdAt),
            "updated_at": iso.string(from: updatedAt)
        ]
        if let calendarID, !calendarID.isEmpty { dict["calendar"] = calendarID }
        if let model, !model.isEmpty { dict["model"] = model }
        if let effort, !effort.isEmpty { dict["effort"] = effort }
        if let targetChatID, !targetChatID.isEmpty { dict["target_chat_id"] = targetChatID }
        if let titleTemplate, !titleTemplate.isEmpty { dict["title_template"] = titleTemplate }
        if let precondition {
            dict["precondition"] = [
                "script": precondition.script,
                "enabled": precondition.enabled
            ] as [String: Any]
        }
        if let tabIdleCloseHours { dict["tab_idle_close_hours"] = tabIdleCloseHours }
        if let lastRunAt { dict["last_run_at"] = iso.string(from: lastRunAt) }
        if let lastRunOutcome { dict["last_run_outcome"] = lastRunOutcome.rawValue }
        if let lastRunSummary, !lastRunSummary.isEmpty { dict["last_run_summary"] = lastRunSummary }
        if let nextRunAt { dict["next_run_at"] = iso.string(from: nextRunAt) }
        dict["stats"] = stats.jsonObject()
        return dict
    }
}

struct FeishuScheduleRunRecord: Codable, Equatable, Identifiable, Sendable {
    enum TriggerKind: String, Codable, Equatable, Sendable {
        case scheduled
        case manual
    }

    enum Outcome: String, Codable, Equatable, Sendable {
        case dispatched
        case completed
        case failed
        case timedOut = "timed_out"
        case interrupted
        case skippedCalendar = "skipped_calendar"
        case skippedPrecondition = "skipped_precondition"
        case skippedOverlap = "skipped_overlap"
        case missed

        var isFailure: Bool {
            switch self {
            case .failed, .timedOut, .interrupted:
                return true
            case .dispatched, .completed, .skippedCalendar, .skippedPrecondition, .skippedOverlap, .missed:
                return false
            }
        }

        var isSkipped: Bool {
            switch self {
            case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
                return true
            case .dispatched, .completed, .failed, .timedOut, .interrupted, .missed:
                return false
            }
        }

        /// Whether a run that settled with this outcome qualifies for idle tab auto-close and post-restart reclaiming.
        var isTabCleanupEligible: Bool {
            switch self {
            case .completed, .failed, .timedOut, .interrupted:
                return true
            case .dispatched, .skippedCalendar, .skippedPrecondition, .skippedOverlap, .missed:
                return false
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self)) ?? ""
            // Tolerate unknown future outcome values without failing the entire run log file.
            self = Outcome(rawValue: raw) ?? .failed
        }
    }

    var id: String = UUID().uuidString.lowercased()
    var taskID: String
    var taskName: String
    var startedAt: Date
    var finishedAt: Date
    var scheduledFor: Date? = nil
    var completedAt: Date? = nil
    var runNumber: Int? = nil
    var triggerKind: TriggerKind
    var outcome: Outcome
    var calendarCheck: FeishuCalendarCheck? = nil
    var messageID: String? = nil
    var paneID: UUID? = nil
    var detail: String = ""

    init(
        id: String = UUID().uuidString.lowercased(),
        taskID: String,
        taskName: String,
        startedAt: Date,
        finishedAt: Date,
        scheduledFor: Date? = nil,
        completedAt: Date? = nil,
        runNumber: Int? = nil,
        triggerKind: TriggerKind,
        outcome: Outcome,
        calendarCheck: FeishuCalendarCheck? = nil,
        messageID: String? = nil,
        paneID: UUID? = nil,
        detail: String = ""
    ) {
        self.id = id
        self.taskID = taskID
        self.taskName = taskName
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.scheduledFor = scheduledFor
        self.completedAt = completedAt
        self.runNumber = runNumber
        self.triggerKind = triggerKind
        self.outcome = outcome
        self.calendarCheck = calendarCheck
        self.messageID = messageID
        self.paneID = paneID
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case taskID
        case taskName
        case startedAt
        case finishedAt
        case scheduledFor
        case completedAt
        case runNumber
        case triggerKind
        case outcome
        case calendarCheck
        case messageID
        case paneID
        case detail
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString.lowercased()
        self.taskID = try container.decode(String.self, forKey: .taskID)
        self.taskName = (try? container.decodeIfPresent(String.self, forKey: .taskName)) ?? ""
        let decodedStart = try container.decode(Date.self, forKey: .startedAt)
        self.startedAt = decodedStart
        self.finishedAt = (try? container.decodeIfPresent(Date.self, forKey: .finishedAt)) ?? decodedStart
        self.scheduledFor = try? container.decodeIfPresent(Date.self, forKey: .scheduledFor)
        self.completedAt = try? container.decodeIfPresent(Date.self, forKey: .completedAt)
        self.runNumber = try? container.decodeIfPresent(Int.self, forKey: .runNumber)
        self.triggerKind = (try? container.decodeIfPresent(TriggerKind.self, forKey: .triggerKind)) ?? .scheduled
        self.outcome = (try? container.decode(Outcome.self, forKey: .outcome)) ?? .failed
        self.calendarCheck = try? container.decodeIfPresent(FeishuCalendarCheck.self, forKey: .calendarCheck)
        self.messageID = try? container.decodeIfPresent(String.self, forKey: .messageID)
        self.paneID = try? container.decodeIfPresent(UUID.self, forKey: .paneID)
        self.detail = (try? container.decodeIfPresent(String.self, forKey: .detail)) ?? ""
    }

    func jsonObject() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var dict: [String: Any] = [
            "id": id,
            "task_id": taskID,
            "task_name": taskName,
            "started_at": iso.string(from: startedAt),
            "finished_at": iso.string(from: finishedAt),
            "trigger_kind": triggerKind.rawValue,
            "outcome": outcome.rawValue,
            "detail": detail
        ]
        if let scheduledFor { dict["scheduled_for"] = iso.string(from: scheduledFor) }
        if let completedAt { dict["completed_at"] = iso.string(from: completedAt) }
        if let runNumber { dict["run_number"] = runNumber }
        if let messageID, !messageID.isEmpty { dict["message_id"] = messageID }
        if let paneID { dict["block_id"] = "block:" + paneID.uuidString.lowercased() }
        if let calendarCheck {
            var cal: [String: Any] = [
                "calendar": calendarCheck.calendar,
                "status": calendarCheck.status.rawValue,
                "reason": calendarCheck.reason.rawValue
            ]
            if let d = calendarCheck.date { cal["date"] = d }
            if let m = calendarCheck.matches { cal["matches"] = m }
            dict["calendar_check"] = cal
        }
        return dict
    }
}

/// Persisted tracking entry for a `launchAgent` run currently waiting to finish.
struct FeishuScheduleActiveRun: Codable, Equatable, Identifiable, Sendable {
    var id: String { runID }
    var runID: String
    var taskID: String
    var taskName: String
    var paneID: UUID? = nil
    var messageID: String? = nil
    var startedAt: Date
    /// Timestamp when the launch command was actually typed into the pane (after waiting for shell readiness).
    /// Optional for backward compatibility with older `feishu-schedule-active-runs.json` files.
    var dispatchedAt: Date? = nil
    var scheduledFor: Date? = nil
    var triggerKind: FeishuScheduleRunRecord.TriggerKind = .scheduled
    var runNumber: Int? = nil
    /// Becomes `true` once the bound pane has been observed running the agent in `.working`.
    var hasObservedWorking: Bool = false
    /// Timestamp when the current continuous `.blocked` state began (`nil` when not blocked).
    var blockedSince: Date? = nil
    /// Ensures the blocked-input owner reminder is sent at most once per run.
    var blockedReminderSent: Bool = false

    init(
        runID: String,
        taskID: String,
        taskName: String,
        paneID: UUID? = nil,
        messageID: String? = nil,
        startedAt: Date,
        dispatchedAt: Date? = nil,
        scheduledFor: Date? = nil,
        triggerKind: FeishuScheduleRunRecord.TriggerKind = .scheduled,
        runNumber: Int? = nil,
        hasObservedWorking: Bool = false,
        blockedSince: Date? = nil,
        blockedReminderSent: Bool = false
    ) {
        self.runID = runID
        self.taskID = taskID
        self.taskName = taskName
        self.paneID = paneID
        self.messageID = messageID
        self.startedAt = startedAt
        self.dispatchedAt = dispatchedAt
        self.scheduledFor = scheduledFor
        self.triggerKind = triggerKind
        self.runNumber = runNumber
        self.hasObservedWorking = hasObservedWorking
        self.blockedSince = blockedSince
        self.blockedReminderSent = blockedReminderSent
    }

    private enum CodingKeys: String, CodingKey {
        case runID
        case taskID
        case taskName
        case paneID
        case messageID
        case startedAt
        case dispatchedAt
        case scheduledFor
        case triggerKind
        case runNumber
        case hasObservedWorking
        case blockedSince
        case blockedReminderSent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.runID = try container.decode(String.self, forKey: .runID)
        self.taskID = try container.decode(String.self, forKey: .taskID)
        self.taskName = (try? container.decodeIfPresent(String.self, forKey: .taskName)) ?? ""
        self.paneID = try? container.decodeIfPresent(UUID.self, forKey: .paneID)
        self.messageID = try? container.decodeIfPresent(String.self, forKey: .messageID)
        self.startedAt = try container.decode(Date.self, forKey: .startedAt)
        self.dispatchedAt = try? container.decodeIfPresent(Date.self, forKey: .dispatchedAt)
        self.scheduledFor = try? container.decodeIfPresent(Date.self, forKey: .scheduledFor)
        self.triggerKind = (try? container.decodeIfPresent(FeishuScheduleRunRecord.TriggerKind.self, forKey: .triggerKind)) ?? .scheduled
        self.runNumber = try? container.decodeIfPresent(Int.self, forKey: .runNumber)
        self.hasObservedWorking = (try? container.decodeIfPresent(Bool.self, forKey: .hasObservedWorking)) ?? false
        self.blockedSince = try? container.decodeIfPresent(Date.self, forKey: .blockedSince)
        self.blockedReminderSent = (try? container.decodeIfPresent(Bool.self, forKey: .blockedReminderSent)) ?? false
    }
}

enum FeishuSchedulePaneActivityProbeResult: Equatable, Sendable {
    /// Pane is live, but no coding agent process or agent hook/status has been observed yet.
    case awaitingAgent
    /// Pane is live and bound to a Feishu topic (or silent run) with an observed agent activity state.
    case activity(FeishuAgentActivityState)
    /// Pane is closed, exited, missing, or no longer bound to a Feishu topic.
    case unavailable(reason: String)
}

struct FeishuScheduleFailureAlertContext: Equatable, Sendable {
    var task: FeishuScheduledTask
    var consecutiveFailures: Int
    var threshold: Int
    var recentFailures: [FeishuScheduleRunRecord]
}

struct FeishuScheduleBlockedReminderContext: Equatable, Sendable {
    var task: FeishuScheduledTask
    var activeRun: FeishuScheduleActiveRun
    var blockedDuration: TimeInterval
}

struct FeishuScheduleCalendarAlertContext: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case expiringSoon = "expiring_soon"
        case outOfCoverage = "out_of_coverage"
    }

    var kind: Kind
    var calendarID: String
    var calendarDisplayName: String
    var coverageEnd: String?
    var daysRemaining: Int?
    var affectedTasks: [FeishuScheduledTask]
    var outOfCoverageDate: String?
    var autoUpdateEnabled: Bool
    var calendarSource: FeishuWorkCalendarSummary.Kind? = nil
}

struct FeishuScheduleMissedAlertItem: Equatable, Sendable {
    var runID: String
    var task: FeishuScheduledTask
    var scheduledFor: Date
    var nextRunAt: Date?
    var recordedAt: Date
}

struct FeishuScheduleMissedAlertContext: Equatable, Sendable {
    enum Source: String, Equatable, Sendable {
        case tick
        case startupReconciliation = "startup_reconciliation"
    }

    var source: Source
    var items: [FeishuScheduleMissedAlertItem]
    var destinationKey: String
}

struct FeishuScheduleTaskCalendarStatus: Equatable, Sendable {
    var calendarID: String
    var isExpired: Bool
    var coverageEnd: String?
    var reason: FeishuCalendarReason?
    var summary: String?
}

private struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct EmptyElement: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                decoded.append(element)
            } else {
                _ = try? container.decode(EmptyElement.self)
            }
        }
        self.elements = decoded
    }
}

// MARK: - Schedule Persistence Store

@MainActor
final class FeishuScheduleStore {
    nonisolated static let tasksDefaultsKey = "feishuBridgeScheduledTasksV1"
    nonisolated static let runsDefaultsKey = "feishuBridgeScheduleRunsV1"
    nonisolated static let activeRunsDefaultsKey = "feishuBridgeScheduleActiveRunsV1"
    nonisolated static let settledTabsDefaultsKey = "feishuBridgeScheduleSettledTabsV1"
    nonisolated static let calendarStateDefaultsKey = "feishuBridgeScheduleCalendarStateV1"
    nonisolated static let maxPersistedRuns = 200

    private let defaults: UserDefaults
    private let fileURL: URL?
    private let runsFileURL: URL?
    private let activeRunsFileURL: URL?
    private let settledTabsFileURL: URL?
    private let calendarStateFileURL: URL?
    let usesStandardDirectory: Bool

    private(set) var tasks: [FeishuScheduledTask] = []
    private(set) var runs: [FeishuScheduleRunRecord] = []
    private(set) var activeRuns: [FeishuScheduleActiveRun] = []
    private(set) var settledTabs: [FeishuScheduleSettledTab] = []
    private(set) var calendarState: FeishuWorkCalendarState = .empty
    private(set) var settledTabsSaveCount: Int = 0

    init(defaults: UserDefaults = .app, storageDirectoryURL: URL? = nil) {
        self.defaults = defaults
        if let dir = storageDirectoryURL {
            self.usesStandardDirectory = false
            self.fileURL = dir.appendingPathComponent("feishu-schedules.json")
            self.runsFileURL = dir.appendingPathComponent("feishu-schedule-runs.json")
            self.activeRunsFileURL = dir.appendingPathComponent("feishu-schedule-active-runs.json")
            self.settledTabsFileURL = dir.appendingPathComponent("feishu-schedule-settled-tabs.json")
            self.calendarStateFileURL = dir.appendingPathComponent("feishu-work-calendar-state.json")
        } else if defaults === UserDefaults.standard {
            self.usesStandardDirectory = true
            let base = FugueStateDirectory.effectiveHomeDirectoryURL()
                .appendingPathComponent("Library/Application Support/Fugue", isDirectory: true)
            self.fileURL = base.appendingPathComponent("feishu-schedules.json")
            self.runsFileURL = base.appendingPathComponent("feishu-schedule-runs.json")
            self.activeRunsFileURL = base.appendingPathComponent("feishu-schedule-active-runs.json")
            self.settledTabsFileURL = base.appendingPathComponent("feishu-schedule-settled-tabs.json")
            self.calendarStateFileURL = base.appendingPathComponent("feishu-work-calendar-state.json")
        } else {
            self.usesStandardDirectory = false
            self.fileURL = nil
            self.runsFileURL = nil
            self.activeRunsFileURL = nil
            self.settledTabsFileURL = nil
            self.calendarStateFileURL = nil
        }
        load()
    }

    func replaceTasks(_ updated: [FeishuScheduledTask]) {
        tasks = updated
        saveTasks()
    }

    /// Shows fugue-server's tasks and runs (`feishu_schedules.v1`) without saving them: the
    /// server keeps them, and this app's own files stay as they were for a server without it.
    func mirrorServerState(tasks: [FeishuScheduledTask], runs: [FeishuScheduleRunRecord]) {
        self.tasks = tasks
        self.runs = runs
    }

    func appendRun(_ record: FeishuScheduleRunRecord) {
        runs.insert(record, at: 0)
        if runs.count > Self.maxPersistedRuns {
            runs.removeLast(runs.count - Self.maxPersistedRuns)
        }
        saveRuns()
    }

    @discardableResult
    func updateRun(id: String, _ mutate: (inout FeishuScheduleRunRecord) -> Void) -> FeishuScheduleRunRecord? {
        guard let idx = runs.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        mutate(&runs[idx])
        saveRuns()
        return runs[idx]
    }

    func replaceActiveRuns(_ updated: [FeishuScheduleActiveRun]) {
        activeRuns = updated
        saveActiveRuns()
    }

    func replaceSettledTabs(_ updated: [FeishuScheduleSettledTab]) {
        settledTabs = updated
        saveSettledTabs()
    }

    func replaceCalendarState(_ updated: FeishuWorkCalendarState) {
        calendarState = updated
        saveCalendarState()
    }

    func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode([FeishuScheduledTask].self, from: data) {
            tasks = decoded
        } else if let data = defaults.data(forKey: Self.tasksDefaultsKey),
                  let decoded = try? decoder.decode([FeishuScheduledTask].self, from: data) {
            tasks = decoded
        }

        if let runsFileURL, let data = try? Data(contentsOf: runsFileURL),
           let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleRunRecord>.self, from: data) {
            runs = decoded.elements
        } else if let data = defaults.data(forKey: Self.runsDefaultsKey),
                  let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleRunRecord>.self, from: data) {
            runs = decoded.elements
        }

        if let activeRunsFileURL, let data = try? Data(contentsOf: activeRunsFileURL),
           let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleActiveRun>.self, from: data) {
            activeRuns = decoded.elements
        } else if let data = defaults.data(forKey: Self.activeRunsDefaultsKey),
                  let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleActiveRun>.self, from: data) {
            activeRuns = decoded.elements
        }

        if let settledTabsFileURL {
            if let data = try? Data(contentsOf: settledTabsFileURL),
               let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleSettledTab>.self, from: data) {
                settledTabs = decoded.elements
            } else {
                settledTabs = []
            }
        } else if let data = defaults.data(forKey: Self.settledTabsDefaultsKey),
                  let decoded = try? decoder.decode(LossyDecodableArray<FeishuScheduleSettledTab>.self, from: data) {
            settledTabs = decoded.elements
        } else {
            settledTabs = []
        }

        if let calendarStateFileURL, let data = try? Data(contentsOf: calendarStateFileURL),
           let decoded = try? decoder.decode(FeishuWorkCalendarState.self, from: data) {
            calendarState = decoded
        } else if let data = defaults.data(forKey: Self.calendarStateDefaultsKey),
                  let decoded = try? decoder.decode(FeishuWorkCalendarState.self, from: data) {
            calendarState = decoded
        }
    }

    private func saveTasks() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(tasks) else { return }
        if let fileURL {
            writeAtomic(data, to: fileURL)
        } else {
            defaults.set(data, forKey: Self.tasksDefaultsKey)
        }
    }

    private func saveRuns() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(runs) else { return }
        if let runsFileURL {
            writeAtomic(data, to: runsFileURL)
        } else {
            defaults.set(data, forKey: Self.runsDefaultsKey)
        }
    }

    private func saveActiveRuns() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(activeRuns) else { return }
        if let activeRunsFileURL {
            writeAtomic(data, to: activeRunsFileURL)
        } else {
            defaults.set(data, forKey: Self.activeRunsDefaultsKey)
        }
    }

    private func saveSettledTabs() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(settledTabs) else { return }
        settledTabsSaveCount += 1
        if let settledTabsFileURL {
            writeAtomic(data, to: settledTabsFileURL)
        } else {
            defaults.set(data, forKey: Self.settledTabsDefaultsKey)
        }
    }

    private func saveCalendarState() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(calendarState) else { return }
        if let calendarStateFileURL {
            writeAtomic(data, to: calendarStateFileURL)
        } else {
            defaults.set(data, forKey: Self.calendarStateDefaultsKey)
        }
    }

    private func writeAtomic(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}

// MARK: - Schedule Engine

@MainActor
final class FeishuScheduleEngine {
    struct DispatchResult: Sendable {
        var outcome: FeishuScheduleRunRecord.Outcome
        var messageID: String? = nil
        var paneID: UUID? = nil
        var detail: String = ""
    }

    typealias TaskDispatcher = @MainActor (
        _ task: FeishuScheduledTask,
        _ triggerKind: FeishuScheduleRunRecord.TriggerKind,
        _ calendarCheck: FeishuCalendarCheck?
    ) async -> DispatchResult

    typealias ScheduledTaskDispatcher = @MainActor (
        _ task: FeishuScheduledTask,
        _ triggerKind: FeishuScheduleRunRecord.TriggerKind,
        _ calendarCheck: FeishuCalendarCheck?,
        _ scheduledAt: Date
    ) async -> DispatchResult

    typealias PaneActivityProbe = @MainActor (_ paneID: UUID) -> FeishuSchedulePaneActivityProbeResult
    typealias FailureAlertSender = @MainActor (_ context: FeishuScheduleFailureAlertContext) async -> Bool
    typealias BlockedReminderSender = @MainActor (_ context: FeishuScheduleBlockedReminderContext) async -> Bool
    typealias CalendarAlertSender = @MainActor (_ context: FeishuScheduleCalendarAlertContext) async -> Bool
    typealias MissedAlertSender = @MainActor (_ context: FeishuScheduleMissedAlertContext) async -> Bool
    typealias PreconditionEvaluator = @Sendable (
        _ task: FeishuScheduledTask,
        _ triggerKind: FeishuScheduleRunRecord.TriggerKind,
        _ fireAt: Date
    ) async -> FeishuSchedulePreconditionResult
    typealias TabCleanupInspector = @MainActor (_ paneID: UUID) -> FeishuScheduleTabCleanupSnapshot?
    typealias TabCloser = @MainActor (_ paneID: UUID) async -> Bool
    typealias LiveScheduledPaneProvider = @MainActor () -> [FeishuScheduleLiveBoundPane]

    static let maxPromptBytes = 256 * 1024
    static let maxPersistedSettledTabs = 256
    static let defaultSettledTabsActivityPersistInterval: TimeInterval = 60
    static let defaultMissingSettledTabExpiryInterval: TimeInterval = 24 * 60 * 60
    static let defaultRestoredPaneOutputGraceInterval: TimeInterval = FeishuScheduleTabCleanup.defaultRestoreOutputGraceInterval
    static let defaultBlockedReminderThreshold: TimeInterval = 15 * 60
    /// Default startup observation deadline covering two 20s confirmation windows plus buffer.
    static let defaultAgentStartupTimeout: TimeInterval = 45.0
    static let maxMissedAlertSendAttempts = 3
    static let calendarExpiryWarningDays = 30
    static let calendarExpiryDailyThresholdDays = 7
    static let calendarExpiryWeeklyCooldown: TimeInterval = 7 * 24 * 60 * 60
    static let calendarExpiryDailyCooldown: TimeInterval = 24 * 60 * 60
    static let calendarExpiryEvaluationInterval: TimeInterval = 60 * 60
    /// What a silent run's prompt starts with. English whatever the UI language (user decision
    /// 2026-12-19; it was Chinese, 本次为静默执行：…), the same words as the server's
    /// `SILENT_PROMPT_PREFIX` (fugue-feishu schedule/engine.rs). Nothing reads it back.
    nonisolated static let silentPromptPrefix = "This is a silent run: do not send progress messages. Use `fugue feishu send` to send a message only when the notification condition stated in the task is met."

    nonisolated static func effectiveLaunchPrompt(for task: FeishuScheduledTask) -> String {
        guard task.silent else { return task.prompt }
        return "\(silentPromptPrefix)\n\n\(task.prompt)"
    }

    let store: FeishuScheduleStore
    var calendarFileURL: URL? = FeishuWorkCalendarRegistry.defaultLocalCalendarsURL
    var autoCalendarFileURL: URL?
    var now: () -> Date = Date.init
    var tickInterval: TimeInterval = 15
    var onTasksChanged: (([FeishuScheduledTask]) -> Void)?
    var onRunsChanged: (([FeishuScheduleRunRecord]) -> Void)?
    /// Optional injectable check for `.group(chatID:)` targets (returns an error message to reject, or `nil` to allow).
    var groupTargetValidator: ((String) -> String?)? = nil
    /// Optional injectable probe inspecting a scheduled run pane's Feishu topic activity state.
    var paneActivityProbe: PaneActivityProbe? = nil
    /// Optional injectable sender for consecutive-failure alerts (returns `true` on successful send).
    var failureAlertSender: FailureAlertSender? = nil
    /// Optional injectable sender for long-blocked reminders (returns `true` on successful send).
    var blockedReminderSender: BlockedReminderSender? = nil
    /// Optional injectable sender for work-calendar expiry & first out-of-coverage alerts (returns `true` on successful send).
    var calendarAlertSender: CalendarAlertSender? = nil
    /// Optional injectable sender for missed execution alerts (returns `true` on successful send).
    var missedAlertSender: MissedAlertSender? = nil
    /// Provides the global default schedule target used to resolve `.inherit` tasks when grouping startup missed alerts.
    var defaultTargetProvider: () -> FeishuScheduleTarget = { .direct }
    /// Provides the global default schedule time zone (IANA identifier, or `nil` for system time zone).
    var defaultTimeZoneProvider: () -> String? = { nil }
    /// Provides the fallback system time zone (defaults to `.current`; injectable in tests).
    var systemTimeZoneProvider: () -> TimeZone = { .current }
    /// Optional injectable destination grouping key provider for startup missed-alert batching.
    /// Defaults to resolving `task.target` against `defaultTargetProvider()`.
    var missedAlertDestinationKeyProvider: ((FeishuScheduledTask) -> String)? = nil
    /// Whether automatic holiday-cn updates are enabled (wired from `FeishuBridgePreferences.scheduleCalendarAutoUpdate`).
    var calendarAutoUpdateEnabledProvider: () -> Bool = { FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate }
    /// Timeout (in seconds) for Bash precondition scripts (default 30s; overridable in tests).
    var preconditionTimeout: TimeInterval = FeishuSchedulePreconditionRunner.defaultTimeout
    /// Combined stdout+stderr byte cap for Bash precondition scripts (default 64 KiB; overridable in tests).
    var preconditionMaxOutputBytes: Int = FeishuSchedulePreconditionRunner.defaultMaxOutputBytes
    /// Optional injectable precondition evaluator (defaults to running `/bin/bash -c` via `FeishuSchedulePreconditionRunner`).
    var preconditionEvaluator: PreconditionEvaluator? = nil
    /// Global default idle tab auto-close threshold in hours (`0` disables auto-close).
    var tabIdleCloseHoursProvider: () -> Double = { FeishuBridgePreferences.defaultScheduleTabIdleCloseHours }
    /// Optional injectable inspector returning live tab pane count, activity state, and last activity timestamp.
    var tabCleanupInspector: TabCleanupInspector? = nil
    /// Optional injectable action that closes the scheduler-created tab for `paneID` (returns `true` if closed).
    var tabCloser: TabCloser? = nil
    /// Optional injectable provider listing currently live panes (with topic bindings or `restoredFromPaneID`)
    /// so settled scheduled-task tabs can be reclaimed across Fugue restarts.
    var liveScheduledPaneProvider: LiveScheduledPaneProvider? = nil
    /// Minimum interval between disk writes triggered solely by `lastActivityAt` updates on settled tabs (default 60s).
    var settledTabsActivityPersistInterval: TimeInterval = FeishuScheduleEngine.defaultSettledTabsActivityPersistInterval
    /// Duration to retain a settled-tab entry whose pane is missing before pruning it (default 24h).
    var missingSettledTabExpiryInterval: TimeInterval = FeishuScheduleEngine.defaultMissingSettledTabExpiryInterval
    /// Post-restore grace window during which terminal output noise does not reset idle-close timing (default 3m).
    var restoredPaneOutputGraceInterval: TimeInterval = FeishuScheduleEngine.defaultRestoredPaneOutputGraceInterval
    /// Global maximum execution duration (in hours) before an active `launchAgent` run times out.
    var maxRunHoursProvider: () -> Double = { FeishuBridgePreferences.defaultScheduleMaxRunHours }
    /// Consecutive failure count threshold before alerting the owner.
    var failureAlertThresholdProvider: () -> Int = { FeishuBridgePreferences.defaultScheduleFailureAlertThreshold }
    /// Continuous `.blocked` duration before sending a one-time owner reminder (default 15 minutes).
    var blockedReminderThreshold: TimeInterval = FeishuScheduleEngine.defaultBlockedReminderThreshold
    /// Maximum duration after dispatch while the pane probe reports `.awaitingAgent` before
    /// failing the run as `"Agent did not start."`.
    var agentStartupTimeout: TimeInterval = FeishuScheduleEngine.defaultAgentStartupTimeout
    var dispatcher: TaskDispatcher {
        didSet {
            let legacy = dispatcher
            scheduledDispatcher = { task, kind, calCheck, _ in
                await legacy(task, kind, calCheck)
            }
        }
    }
    var scheduledDispatcher: ScheduledTaskDispatcher

    lazy var calendarUpdater: FeishuWorkCalendarUpdater = {
        let updater = FeishuWorkCalendarUpdater(
            localFileURLProvider: { [weak self] in self?.calendarFileURL },
            autoFileURLProvider: { [weak self] in self?.autoCalendarFileURL },
            now: { [weak self] in self?.now() ?? Date() },
            isEnabledProvider: { [weak self] in
                self?.calendarAutoUpdateEnabledProvider() ?? FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate
            },
            initialStatus: store.calendarState.lastAutoUpdateStatus
        )
        updater.onStatusChanged = { [weak self] status in
            guard let self else { return }
            var state = self.store.calendarState
            state.lastAutoUpdateStatus = status
            self.store.replaceCalendarState(state)
        }
        updater.onCalendarUpdated = { [weak self] in
            self?.refreshNextRunsAfterCalendarUpdate(calendarID: FeishuWorkCalendarRegistry.chinaCalendarID)
        }
        return updater
    }()

    private struct PendingMissedAlert {
        let id: String
        var context: FeishuScheduleMissedAlertContext
        var attempts: Int = 0
        var inFlight: Bool = false
        var awaitingNextTickRetry: Bool = false
    }

    private(set) var settledTabs: [FeishuScheduleSettledTab] = []
    private var hasPendingSettledTabsPersist = false
    private var lastSettledTabsActivityPersistAt: Date? = nil
    private(set) var calendarExpiryEvaluationCount: Int = 0
    private(set) var abandonedMissedAlertCount: Int = 0
    private var pendingMissedAlerts: [PendingMissedAlert] = []
    private var missedAlertTasks: [String: Task<Void, Never>] = [:]
    private var timer: Timer?
    private var isStarted = false
    private var lastScheduledAutoUpdateCheckAt: Date? = nil
    private var lastCalendarExpiryEvaluationAt: Date? = nil
    private var dispatchedSlots = Set<String>()
    private var inFlightTaskIDs = Set<String>()

    var pendingMissedAlertCount: Int { pendingMissedAlerts.count }

    /// Awaits all currently in-flight non-blocking missed-alert send tasks. Intended for tests.
    func waitForInFlightMissedAlerts() async {
        while !missedAlertTasks.isEmpty {
            let active = Array(missedAlertTasks.values)
            for task in active {
                await task.value
            }
        }
    }

    init(
        store: FeishuScheduleStore,
        dispatcher: @escaping TaskDispatcher
    ) {
        self.store = store
        self.settledTabs = store.settledTabs
        self.autoCalendarFileURL = store.usesStandardDirectory ? FeishuWorkCalendarRegistry.defaultAutoCalendarsURL : nil
        self.dispatcher = dispatcher
        self.scheduledDispatcher = { task, kind, calCheck, _ in
            await dispatcher(task, kind, calCheck)
        }
        fillMissingNextRuns(reference: Date())
    }

    init(
        store: FeishuScheduleStore,
        scheduledDispatcher: @escaping ScheduledTaskDispatcher
    ) {
        self.store = store
        self.settledTabs = store.settledTabs
        self.autoCalendarFileURL = store.usesStandardDirectory ? FeishuWorkCalendarRegistry.defaultAutoCalendarsURL : nil
        self.scheduledDispatcher = scheduledDispatcher
        self.dispatcher = { task, kind, calCheck in
            await scheduledDispatcher(task, kind, calCheck, Date())
        }
        fillMissingNextRuns(reference: Date())
    }

    deinit {
        timer?.invalidate()
        for task in missedAlertTasks.values {
            task.cancel()
        }
    }

    var tasks: [FeishuScheduledTask] { store.tasks }
    var runs: [FeishuScheduleRunRecord] { store.runs }
    var activeRuns: [FeishuScheduleActiveRun] { store.activeRuns }

    func hasActiveRun(for taskID: String) -> Bool {
        store.activeRuns.contains { $0.taskID == taskID }
    }

    func hasActiveRun(forPaneID paneID: UUID) -> Bool {
        store.activeRuns.contains { $0.paneID == paneID }
    }

    /// Associates a lazily-created Feishu topic root message ID (e.g. first `fugue feishu send`
    /// from a silent scheduled run) with the active run and its persisted run record.
    func recordTopicRootMessageID(_ rootMessageID: String, forPaneID paneID: UUID) {
        let trimmed = rootMessageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var matchedRunIDs = Set<String>()
        var updatedActive = store.activeRuns
        var activeChanged = false
        for idx in updatedActive.indices where updatedActive[idx].paneID == paneID {
            matchedRunIDs.insert(updatedActive[idx].runID)
            if updatedActive[idx].messageID != trimmed {
                updatedActive[idx].messageID = trimmed
                activeChanged = true
            }
        }
        if activeChanged {
            store.replaceActiveRuns(updatedActive)
        }

        if matchedRunIDs.isEmpty,
           let latest = store.runs.first(where: { $0.paneID == paneID }) {
            matchedRunIDs.insert(latest.id)
        }
        var runsChanged = false
        for runID in matchedRunIDs {
            if store.updateRun(id: runID, { record in
                if record.messageID != trimmed {
                    record.messageID = trimmed
                }
            }) != nil {
                runsChanged = true
            }
        }
        if runsChanged {
            onRunsChanged?(store.runs)
        }

        var settledChanged = false
        for idx in settledTabs.indices where settledTabs[idx].paneID == paneID || matchedRunIDs.contains(settledTabs[idx].runID) {
            if settledTabs[idx].rootMessageID != trimmed {
                settledTabs[idx].rootMessageID = trimmed
                settledChanged = true
            }
        }
        if settledChanged {
            persistSettledTabsImmediately(at: now(), includesActivityFlush: false)
        }
    }

    func trackSettledTab(_ entry: FeishuScheduleSettledTab) {
        settledTabs.removeAll { existing in
            existing.runID == entry.runID || existing.paneID == entry.paneID
        }
        settledTabs.append(entry)
        if settledTabs.count > Self.maxPersistedSettledTabs {
            settledTabs.removeFirst(settledTabs.count - Self.maxPersistedSettledTabs)
        }
        persistSettledTabsImmediately(at: now(), includesActivityFlush: false)
    }

    func flushPendingSettledTabsPersistence() {
        guard hasPendingSettledTabsPersist else { return }
        store.replaceSettledTabs(settledTabs)
        hasPendingSettledTabsPersist = false
        lastSettledTabsActivityPersistAt = now()
    }

    /// Captures any un-ticked qualifying activity on live settled tabs and flushes pending writes right before shutdown.
    func syncSettledTabsActivityForShutdown(at overrideNow: Date? = nil) {
        let current = overrideNow ?? now()
        if let inspector = tabCleanupInspector {
            let graceInterval = max(0, restoredPaneOutputGraceInterval)
            for idx in settledTabs.indices {
                let entry = settledTabs[idx]
                guard !hasActiveRun(forPaneID: entry.paneID),
                      let snapshot = inspector(entry.paneID) else {
                    continue
                }
                let effective = FeishuScheduleTabCleanup.effectiveLastActivityAt(
                    persistedLastActivityAt: entry.lastActivityAt,
                    snapshot: snapshot,
                    now: current,
                    restoreGraceInterval: graceInterval
                )
                if effective > entry.lastActivityAt {
                    settledTabs[idx].lastActivityAt = effective
                    hasPendingSettledTabsPersist = true
                }
            }
        }
        if hasPendingSettledTabsPersist {
            store.replaceSettledTabs(settledTabs)
            hasPendingSettledTabsPersist = false
            lastSettledTabsActivityPersistAt = current
        }
    }

    private func persistSettledTabsImmediately(at current: Date, includesActivityFlush: Bool) {
        let flushedActivity = includesActivityFlush || hasPendingSettledTabsPersist
        store.replaceSettledTabs(settledTabs)
        hasPendingSettledTabsPersist = false
        if flushedActivity {
            lastSettledTabsActivityPersistAt = current
        }
    }

    func runtimeTimeZone(for task: FeishuScheduledTask) -> TimeZone {
        task.runtimeTimeZone(
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        )
    }

    func runtimeTimeZoneIdentifier(for task: FeishuScheduledTask) -> String {
        task.runtimeTimeZoneIdentifier(
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        )
    }

    func timeZoneSource(for task: FeishuScheduledTask) -> String {
        task.resolvedTimeZoneSource(defaultTimeZoneID: defaultTimeZoneProvider())
    }

    private func resolvedDefaultTimeZoneIdentifier() -> String {
        defaultTimeZoneProvider().flatMap(FugueScheduleTimeZone.validatedIdentifier)
            ?? systemTimeZoneProvider().identifier
    }

    func catchUpGraceWindow(for trigger: FeishuScheduleTrigger, scheduledAt: Date) -> TimeInterval? {
        trigger.catchUpGraceWindow(
            from: scheduledAt,
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        )
    }

    func start() {
        guard timer == nil else { return }
        isStarted = true
        let startTime = now()
        lastScheduledAutoUpdateCheckAt = startTime
        let pendingAlerts = reconcileStartupState(at: startTime)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = self.launchEligibleMissedAlertSends()
            for alert in pendingAlerts {
                await self.deliverFailureAlertIfNeeded(alert, at: self.now())
            }
            if self.autoCalendarFileURL != nil {
                await self.runScheduledCalendarAutoUpdateIfNeeded(at: self.now(), force: true)
            }
            await self.evaluateCalendarExpiryReminders(at: self.now(), force: true)
        }
        let t = Timer(timeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tick()
            }
        }
        t.tolerance = min(2.0, tickInterval * 0.2)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
        flushPendingSettledTabsPersistence()
        for task in missedAlertTasks.values {
            task.cancel()
        }
        missedAlertTasks.removeAll()
        for idx in pendingMissedAlerts.indices {
            pendingMissedAlerts[idx].inFlight = false
        }
    }

    func workCalendarAutoUpdateStatus() -> FeishuWorkCalendarAutoUpdateStatus {
        calendarUpdater.currentStatus()
    }

    @discardableResult
    func refreshWorkCalendars(at overrideNow: Date? = nil) async -> FeishuWorkCalendarAutoUpdateStatus {
        let checkTime = overrideNow ?? now()
        lastScheduledAutoUpdateCheckAt = checkTime
        let status = await calendarUpdater.checkForUpdates(at: checkTime)
        await evaluateCalendarExpiryReminders(at: checkTime, force: true)
        return status
    }

    /// Evaluates active tasks' bound work calendars and sends owner DM reminders when coverage ends
    /// within 30 days without next year's data (> 7 days: at most once per 7 days; <= 7 days: at most once per day).
    /// Periodic tick evaluations are throttled to at most once per hour; startup and manual refresh pass `force: true`.
    func evaluateCalendarExpiryReminders(at overrideNow: Date? = nil, force: Bool = false) async {
        let current = overrideNow ?? now()
        var tasksByCalendar: [String: [FeishuScheduledTask]] = [:]
        for task in store.tasks where task.state == .active {
            guard let calID = FeishuWorkCalendarRegistry.normalizeCalendarID(task.calendarID) else {
                continue
            }
            tasksByCalendar[calID, default: []].append(task)
        }
        guard !tasksByCalendar.isEmpty else { return }

        if !force,
           let lastEvaluated = lastCalendarExpiryEvaluationAt,
           current.timeIntervalSince(lastEvaluated) < Self.calendarExpiryEvaluationInterval {
            return
        }
        lastCalendarExpiryEvaluationAt = current
        calendarExpiryEvaluationCount += 1

        var state = store.calendarState
        var stateChanged = false
        var pendingContexts: [(calendarID: String, coverageEnd: String, context: FeishuScheduleCalendarAlertContext)] = []
        let autoEnabled = calendarAutoUpdateEnabledProvider()

        for calendarID in tasksByCalendar.keys.sorted() {
            guard let affectedTasks = tasksByCalendar[calendarID], !affectedTasks.isEmpty else { continue }
            guard let resolution = try? FeishuWorkCalendarRegistry.resolveDetailed(
                calendarID: calendarID,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL
            ) else {
                continue
            }
            let def = resolution.definition
            guard let daysRemaining = FeishuWorkCalendarRegistry.daysUntilCoverageEnd(for: def, at: current) else {
                continue
            }
            if daysRemaining > Self.calendarExpiryWarningDays {
                if state.lastExpiryReminderCoverageEndByCalendar[calendarID] != nil,
                   state.lastExpiryReminderCoverageEndByCalendar[calendarID] != def.coverage.end {
                    state.lastExpiryReminderAtByCalendar.removeValue(forKey: calendarID)
                    state.lastExpiryReminderCoverageEndByCalendar.removeValue(forKey: calendarID)
                    stateChanged = true
                }
                continue
            }
            guard daysRemaining >= 0 else {
                // Already past coverage; handled by immediate out-of-coverage failure alerts.
                continue
            }

            let cooldown: TimeInterval = (daysRemaining > Self.calendarExpiryDailyThresholdDays)
                ? Self.calendarExpiryWeeklyCooldown
                : Self.calendarExpiryDailyCooldown
            if let lastReminded = state.lastExpiryReminderAtByCalendar[calendarID],
               current.timeIntervalSince(lastReminded) < cooldown {
                continue
            }

            let displayName = def.displayNames?.localized.isEmpty == false ? def.displayNames!.localized : calendarID
            let context = FeishuScheduleCalendarAlertContext(
                kind: .expiringSoon,
                calendarID: calendarID,
                calendarDisplayName: displayName,
                coverageEnd: def.coverage.end,
                daysRemaining: daysRemaining,
                affectedTasks: affectedTasks,
                outOfCoverageDate: nil,
                autoUpdateEnabled: autoEnabled,
                calendarSource: resolution.source
            )
            pendingContexts.append((calendarID, def.coverage.end, context))
        }

        if stateChanged {
            store.replaceCalendarState(state)
        }

        guard let sender = calendarAlertSender, !pendingContexts.isEmpty else { return }
        for item in pendingContexts {
            let sent = await sender(item.context)
            if sent {
                var latestState = store.calendarState
                latestState.lastExpiryReminderAtByCalendar[item.calendarID] = current
                latestState.lastExpiryReminderCoverageEndByCalendar[item.calendarID] = item.coverageEnd
                store.replaceCalendarState(latestState)
            }
        }
    }

    func calendarStatus(for task: FeishuScheduledTask, at reference: Date? = nil) -> FeishuScheduleTaskCalendarStatus? {
        guard let calID = FeishuWorkCalendarRegistry.normalizeCalendarID(task.calendarID) else {
            return nil
        }
        let current = reference ?? now()
        let def = try? FeishuWorkCalendarRegistry.resolve(
            calendarID: calID,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL
        )
        let nowCheck = FeishuWorkCalendarRegistry.checkForTask(
            calendarID: calID,
            dayType: task.calendarDayType,
            isOnceTrigger: task.trigger.isOnce,
            at: current,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL
        )
        let previewCheck: FeishuCalendarCheck?
        if task.state == .active && !task.trigger.isOnce {
            previewCheck = preview(for: task, at: current).calendarCheck
        } else {
            previewCheck = nil
        }
        let isExpired = (nowCheck?.reason == .calendarOutOfCoverage)
            || (previewCheck?.reason == .calendarOutOfCoverage)
        let effectiveCheck = (previewCheck?.status == .error) ? previewCheck : nowCheck
        return FeishuScheduleTaskCalendarStatus(
            calendarID: calID,
            isExpired: isExpired,
            coverageEnd: def?.coverage.end,
            reason: effectiveCheck?.reason,
            summary: effectiveCheck?.localizedSummary
        )
    }

    private func runScheduledCalendarAutoUpdateIfNeeded(at current: Date, force: Bool) async {
        guard autoCalendarFileURL != nil else { return }
        guard calendarAutoUpdateEnabledProvider() else { return }
        if !force,
           let lastCheck = lastScheduledAutoUpdateCheckAt,
           current.timeIntervalSince(lastCheck) < FeishuWorkCalendarUpdater.checkInterval {
            return
        }
        lastScheduledAutoUpdateCheckAt = current
        _ = await calendarUpdater.checkForUpdates(at: current)
    }

    private func refreshNextRunsAfterCalendarUpdate(calendarID: String) {
        let current = now()
        var all = store.tasks
        var changed = false
        for idx in all.indices {
            guard all[idx].state == .active,
                  all[idx].calendarID == calendarID,
                  !all[idx].trigger.isOnce else {
                continue
            }
            if let existingNext = all[idx].nextRunAt, existingNext <= current {
                // Leave already-due occurrences untouched so the next tick processes them normally.
                continue
            }
            let preview = all[idx].trigger.nextEligibleRun(
                after: current,
                calendarID: all[idx].calendarID,
                dayType: all[idx].calendarDayType,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL,
                defaultTimeZoneID: defaultTimeZoneProvider(),
                systemTimeZone: systemTimeZoneProvider()
            )
            if preview.calendarCheck?.reason != .calendarOutOfCoverage,
               all[idx].stats.calendarOutOfCoverageAlertSentAt != nil {
                all[idx].stats.calendarOutOfCoverageAlertSentAt = nil
                changed = true
            }
            if preview.nextRunAt != all[idx].nextRunAt {
                all[idx].nextRunAt = preview.nextRunAt
                all[idx].updatedAt = current
                changed = true
            }
        }
        if changed {
            persistTasks(all)
        }
    }

    /// Reconciles persisted active runs (marking unreachable ones `.interrupted`) and fast-forwards
    /// recurring tasks that missed their catch-up window during downtime (recording one `.missed` entry each).
    func reconcileOnStartup(at overrideNow: Date? = nil) async {
        let current = overrideNow ?? now()
        let pendingAlerts = reconcileStartupState(at: current)
        let launchedMissed = launchEligibleMissedAlertSends()
        for alert in pendingAlerts {
            await deliverFailureAlertIfNeeded(alert, at: overrideNow ?? now())
        }
        if launchedMissed {
            await Task.yield()
        }
    }

    /// Records that a live active run's pane was observed in `.working` (e.g. from sync engine updates
    /// between 15-second schedule ticks).
    func markActiveRunObservedWorking(paneID: UUID) {
        guard !store.activeRuns.isEmpty else { return }
        var updated = store.activeRuns
        var changed = false
        for idx in updated.indices where updated[idx].paneID == paneID {
            if !updated[idx].hasObservedWorking {
                updated[idx].hasObservedWorking = true
                changed = true
            }
            if updated[idx].blockedSince != nil {
                updated[idx].blockedSince = nil
                changed = true
            }
        }
        if changed {
            store.replaceActiveRuns(updated)
        }
    }

    /// Fails any active run on `paneID` that has never been observed working (e.g. when launch
    /// confirmation exhausts its retry Enter window without the agent ever starting).
    func failActiveRun(paneID: UUID, detail: String, at overrideNow: Date? = nil) async {
        guard !store.activeRuns.isEmpty else { return }
        let current = overrideNow ?? now()
        let threshold = max(1, failureAlertThresholdProvider())

        var allTasks = store.tasks
        var remainingActive: [FeishuScheduleActiveRun] = []
        var activeChanged = false
        var tasksChanged = false
        var runsChanged = false
        var pendingAlertTaskIDs: [String] = []

        for activeRun in store.activeRuns {
            guard activeRun.paneID == paneID, !activeRun.hasObservedWorking else {
                remainingActive.append(activeRun)
                continue
            }
            activeChanged = true
            runsChanged = true
            settleRunRecord(activeRun: activeRun, outcome: .failed, detail: detail, settledAt: current)
            let rootMsgID = activeRun.messageID ?? store.runs.first(where: { $0.id == activeRun.runID })?.messageID
            trackSettledTab(FeishuScheduleSettledTab(
                runID: activeRun.runID,
                taskID: activeRun.taskID,
                rootMessageID: rootMsgID,
                paneID: paneID,
                outcome: .failed,
                settledAt: current,
                lastActivityAt: current
            ))
            if let idx = allTasks.firstIndex(where: { $0.id == activeRun.taskID }) {
                applySettlementToTask(
                    &allTasks[idx],
                    outcome: .failed,
                    detail: detail,
                    settledAt: current
                )
                tasksChanged = true
                if allTasks[idx].stats.consecutiveFailures >= threshold,
                   allTasks[idx].stats.failureAlertSentAt == nil,
                   !pendingAlertTaskIDs.contains(allTasks[idx].id) {
                    pendingAlertTaskIDs.append(allTasks[idx].id)
                }
            }
        }

        if activeChanged {
            store.replaceActiveRuns(remainingActive)
        }
        if runsChanged {
            onRunsChanged?(store.runs)
        }
        if tasksChanged {
            persistTasks(allTasks)
        }

        for taskID in pendingAlertTaskIDs {
            if let freshTask = store.tasks.first(where: { $0.id == taskID }),
               freshTask.stats.consecutiveFailures >= threshold,
               freshTask.stats.failureAlertSentAt == nil {
                let context = makeFailureAlertContext(for: freshTask)
                await deliverFailureAlertIfNeeded(context, at: overrideNow ?? now())
            }
        }
    }

    // MARK: - CRUD & Shared Validation

    private struct ValidatedTaskConfiguration {
        let cleanPrompt: String
        let normalizedCalendarID: String?
        let normalizedTarget: FeishuScheduleTarget
        let normalizedTitleTemplate: String?
        let normalizedPrecondition: FeishuSchedulePrecondition?
        let tabIdleCloseHours: Double?
    }

    private func validateTaskConfiguration(
        trigger: FeishuScheduleTrigger,
        prompt: String,
        calendarID: String?,
        target: FeishuScheduleTarget,
        titleTemplate: String?,
        precondition: FeishuSchedulePrecondition?,
        tabIdleCloseHours: Double?,
        validateGroupTargetExclusivity: Bool = true
    ) throws -> ValidatedTaskConfiguration {
        try trigger.validate()

        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else {
            throw LocalScheduleError.emptyPrompt
        }
        guard cleanPrompt.utf8.count <= Self.maxPromptBytes else {
            throw LocalScheduleError.promptTooLarge(bytes: cleanPrompt.utf8.count, maxBytes: Self.maxPromptBytes)
        }

        let normalizedCal: String?
        if let rawCal = calendarID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCal.isEmpty,
           rawCal.lowercased() != "none" {
            guard !trigger.isOnce else {
                throw LocalScheduleError.calendarUnsupportedForOnce
            }
            guard let validID = FeishuWorkCalendarRegistry.normalizeCalendarID(rawCal) else {
                throw LocalScheduleError.invalidCalendar(rawCal)
            }
            do {
                _ = try FeishuWorkCalendarRegistry.resolve(
                    calendarID: validID,
                    localFileURL: calendarFileURL,
                    autoFileURL: autoCalendarFileURL
                )
            } catch {
                throw LocalScheduleError.invalidCalendar(validID)
            }
            normalizedCal = validID
        } else {
            normalizedCal = nil
        }

        let normalizedTarget: FeishuScheduleTarget
        switch target {
        case .inherit, .direct:
            normalizedTarget = target
        case .group(let rawChatID):
            let trimmedChatID = rawChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard FeishuScheduleTarget.isValidGroupChatID(trimmedChatID) else {
                throw LocalScheduleError.invalidGroupTarget(rawChatID)
            }
            if validateGroupTargetExclusivity,
               let rejection = groupTargetValidator?(trimmedChatID),
               !rejection.isEmpty {
                throw LocalScheduleError.groupTargetRejected(rejection)
            }
            normalizedTarget = .group(chatID: trimmedChatID)
        }

        let normalizedTitleTemplate: String?
        if let rawTemplate = titleTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTemplate.isEmpty {
            try FeishuScheduleTitleTemplate.validate(rawTemplate)
            normalizedTitleTemplate = rawTemplate
        } else {
            normalizedTitleTemplate = nil
        }

        let normalizedPrecondition: FeishuSchedulePrecondition?
        if let pre = precondition {
            guard !pre.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LocalScheduleError.emptyPreconditionScript
            }
            let scriptBytes = pre.script.utf8.count
            guard scriptBytes <= FeishuSchedulePrecondition.maxScriptBytes else {
                throw LocalScheduleError.preconditionTooLarge(
                    bytes: scriptBytes,
                    maxBytes: FeishuSchedulePrecondition.maxScriptBytes
                )
            }
            normalizedPrecondition = pre
        } else {
            normalizedPrecondition = nil
        }

        if let hours = tabIdleCloseHours {
            guard hours.isFinite && hours >= 0 else {
                throw LocalScheduleError.invalidTabIdleCloseHours
            }
        }

        return ValidatedTaskConfiguration(
            cleanPrompt: cleanPrompt,
            normalizedCalendarID: normalizedCal,
            normalizedTarget: normalizedTarget,
            normalizedTitleTemplate: normalizedTitleTemplate,
            normalizedPrecondition: normalizedPrecondition,
            tabIdleCloseHours: tabIdleCloseHours
        )
    }

    @discardableResult
    func addTask(
        name: String,
        trigger: FeishuScheduleTrigger,
        calendarID: String? = nil,
        calendarDayType: FeishuCalendarDayType = .workday,
        agent: FeishuLauncherAgent = .claude,
        model: String? = nil,
        effort: String? = nil,
        workingDirectory: String = "~",
        prompt: String,
        targetChatID: String? = nil,
        target: FeishuScheduleTarget? = nil,
        deliveryMode: FeishuScheduledTask.DeliveryMode = .launchAgent,
        titleTemplate: String? = nil,
        precondition: FeishuSchedulePrecondition? = nil,
        silent: Bool = false,
        missedAlert: Bool = true,
        tabIdleCloseHours: Double? = nil
    ) throws -> FeishuScheduledTask {
        let resolvedInputTarget: FeishuScheduleTarget
        if let target {
            resolvedInputTarget = target
        } else if let rawChat = targetChatID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawChat.isEmpty {
            if rawChat.hasPrefix("ou_") {
                resolvedInputTarget = .inherit
            } else {
                resolvedInputTarget = .group(chatID: rawChat)
            }
        } else {
            resolvedInputTarget = .inherit
        }

        let resolvedTrigger: FeishuScheduleTrigger
        if case .cron(let expr, let rawTZ) = trigger {
            if let rawTZ, !rawTZ.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw LocalScheduleError.invalidTimeZone(rawTZ)
                }
                resolvedTrigger = .cron(expression: expr, timeZoneID: validTZ)
            } else {
                resolvedTrigger = .cron(expression: expr, timeZoneID: resolvedDefaultTimeZoneIdentifier())
            }
        } else {
            resolvedTrigger = trigger
        }

        let validated = try validateTaskConfiguration(
            trigger: resolvedTrigger,
            prompt: prompt,
            calendarID: calendarID,
            target: resolvedInputTarget,
            titleTemplate: titleTemplate,
            precondition: precondition,
            tabIdleCloseHours: tabIdleCloseHours
        )

        let current = now()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty
            ? String(validated.cleanPrompt.prefix(36))
            : trimmedName
        let cleanCWD = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = resolvedTrigger.nextEligibleRun(
            after: current,
            calendarID: validated.normalizedCalendarID,
            dayType: calendarDayType,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL,
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        )

        let task = FeishuScheduledTask(
            id: UUID().uuidString.lowercased(),
            name: resolvedName,
            state: .active,
            trigger: resolvedTrigger,
            calendarID: validated.normalizedCalendarID,
            calendarDayType: calendarDayType,
            agent: agent,
            model: model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            effort: effort?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            workingDirectory: cleanCWD.isEmpty ? "~" : cleanCWD,
            prompt: validated.cleanPrompt,
            target: validated.normalizedTarget,
            deliveryMode: deliveryMode,
            titleTemplate: validated.normalizedTitleTemplate,
            precondition: validated.normalizedPrecondition,
            silent: silent,
            missedAlert: missedAlert,
            tabIdleCloseHours: validated.tabIdleCloseHours,
            createdAt: current,
            updatedAt: current,
            nextRunAt: preview.nextRunAt
        )
        var all = store.tasks
        all.insert(task, at: 0)
        persistTasks(all)
        return task
    }

    @discardableResult
    func updateTask(idOrName: String, patch: FeishuScheduledTaskPatch) throws -> FeishuScheduledTask {
        guard let existing = findTask(matching: idOrName),
              let idx = store.tasks.firstIndex(where: { $0.id == existing.id }) else {
            throw LocalScheduleError.taskNotFound(idOrName)
        }
        guard !patch.isEmpty else {
            throw LocalScheduleError.emptyUpdate
        }
        guard !inFlightTaskIDs.contains(existing.id) else {
            throw LocalScheduleError.taskInFlight(existing.name)
        }

        var updated = existing

        if let rawName = patch.name {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw LocalScheduleError.emptyName
            }
            updated.name = trimmed
        }
        let validatedPatchTimeZone: String?
        if let rawTZ = patch.timeZoneID {
            guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                throw LocalScheduleError.invalidTimeZone(rawTZ)
            }
            validatedPatchTimeZone = validTZ
        } else {
            validatedPatchTimeZone = nil
        }

        if let patchedTrigger = patch.trigger {
            switch patchedTrigger {
            case .cron(let expr, let rawTriggerTZ):
                let resolvedTZ: String
                if let explicitPatchTZ = validatedPatchTimeZone {
                    resolvedTZ = explicitPatchTZ
                } else if let rawTriggerTZ, !rawTriggerTZ.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard let validTriggerTZ = FugueScheduleTimeZone.validatedIdentifier(rawTriggerTZ) else {
                        throw LocalScheduleError.invalidTimeZone(rawTriggerTZ)
                    }
                    resolvedTZ = validTriggerTZ
                } else if case .cron(_, let existingTZ) = existing.trigger,
                          let existingTZ,
                          let validExistingTZ = FugueScheduleTimeZone.validatedIdentifier(existingTZ) {
                    resolvedTZ = validExistingTZ
                } else {
                    resolvedTZ = resolvedDefaultTimeZoneIdentifier()
                }
                updated.trigger = .cron(expression: expr, timeZoneID: resolvedTZ)
            case .once, .interval:
                if validatedPatchTimeZone != nil {
                    throw LocalScheduleError.timeZoneUnsupportedForNonCron
                }
                updated.trigger = patchedTrigger
            }
        } else if let explicitPatchTZ = validatedPatchTimeZone {
            guard case .cron(let existingExpr, _) = existing.trigger else {
                throw LocalScheduleError.timeZoneUnsupportedForNonCron
            }
            updated.trigger = .cron(expression: existingExpr, timeZoneID: explicitPatchTZ)
        }
        if let rawCal = patch.calendarID {
            let trimmed = rawCal.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "none" {
                updated.calendarID = nil
            } else {
                updated.calendarID = trimmed
            }
        }
        if let dayType = patch.calendarDayType {
            updated.calendarDayType = dayType
        }
        if let agent = patch.agent {
            updated.agent = agent
        }
        if let rawModel = patch.model {
            updated.model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        if let rawEffort = patch.effort {
            updated.effort = rawEffort.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        if let rawCWD = patch.workingDirectory {
            let cleanCWD = rawCWD.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.workingDirectory = cleanCWD.isEmpty ? "~" : cleanCWD
        }
        if let prompt = patch.prompt {
            updated.prompt = prompt
        }
        if let deliveryMode = patch.deliveryMode {
            updated.deliveryMode = deliveryMode
        }
        if let target = patch.target {
            updated.target = target
        }
        if let rawTitleTemplate = patch.titleTemplate {
            updated.titleTemplate = rawTitleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        if let prePatch = patch.precondition {
            switch prePatch {
            case .set(let script, let enabled):
                updated.precondition = FeishuSchedulePrecondition(script: script, enabled: enabled ?? true)
            case .clear:
                updated.precondition = nil
            case .setEnabled(let enabled):
                guard var currentPre = updated.precondition else {
                    throw LocalScheduleError.missingPreconditionForToggle
                }
                currentPre.enabled = enabled
                updated.precondition = currentPre
            }
        }
        if let silent = patch.silent {
            updated.silent = silent
        }
        if let missedAlert = patch.missedAlert {
            updated.missedAlert = missedAlert
        }
        if let idlePatch = patch.tabIdleCloseHours {
            switch idlePatch {
            case .set(let hours):
                updated.tabIdleCloseHours = hours
            case .clear:
                updated.tabIdleCloseHours = nil
            }
        }

        let targetChanged: Bool = {
            guard let patchedTarget = patch.target else { return false }
            func normalized(_ target: FeishuScheduleTarget) -> FeishuScheduleTarget {
                if case .group(let id) = target {
                    return .group(chatID: id.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return target
            }
            return normalized(patchedTarget) != normalized(existing.target)
        }()

        let validated = try validateTaskConfiguration(
            trigger: updated.trigger,
            prompt: updated.prompt,
            calendarID: updated.calendarID,
            target: updated.target,
            titleTemplate: updated.titleTemplate,
            precondition: updated.precondition,
            tabIdleCloseHours: updated.tabIdleCloseHours,
            validateGroupTargetExclusivity: targetChanged
        )

        updated.prompt = validated.cleanPrompt
        updated.calendarID = validated.normalizedCalendarID
        updated.target = validated.normalizedTarget
        updated.titleTemplate = validated.normalizedTitleTemplate
        updated.precondition = validated.normalizedPrecondition
        updated.tabIdleCloseHours = validated.tabIdleCloseHours

        let current = now()
        updated.updatedAt = current

        let scheduleChanged = updated.trigger != existing.trigger
            || updated.calendarID != existing.calendarID
            || updated.calendarDayType != existing.calendarDayType
        if updated.calendarID != existing.calendarID {
            updated.stats.calendarOutOfCoverageAlertSentAt = nil
        }
        if scheduleChanged {
            if updated.state == .active {
                updated.nextRunAt = updated.trigger.nextEligibleRun(
                    after: current,
                    calendarID: updated.calendarID,
                    dayType: updated.calendarDayType,
                    localFileURL: calendarFileURL,
                    autoFileURL: autoCalendarFileURL,
                    defaultTimeZoneID: defaultTimeZoneProvider(),
                    systemTimeZone: systemTimeZoneProvider()
                ).nextRunAt
            } else {
                updated.nextRunAt = nil
            }
        }

        var all = store.tasks
        all[idx] = updated
        persistTasks(all)
        return updated
    }

    func findTask(matching query: String) -> FeishuScheduledTask? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        if let exactID = store.tasks.first(where: { $0.id.lowercased() == needle }) {
            return exactID
        }
        if let prefixID = store.tasks.first(where: { $0.id.lowercased().hasPrefix(needle) }) {
            return prefixID
        }
        if let exactName = store.tasks.first(where: { $0.name.lowercased() == needle }) {
            return exactName
        }
        return store.tasks.first(where: { $0.name.lowercased().contains(needle) })
    }

    @discardableResult
    func setPaused(_ paused: Bool, idOrName: String) -> FeishuScheduledTask? {
        guard let target = findTask(matching: idOrName),
              let idx = store.tasks.firstIndex(where: { $0.id == target.id }) else {
            return nil
        }
        var all = store.tasks
        var task = all[idx]
        let current = now()
        if paused {
            task.state = .paused
            task.nextRunAt = nil
        } else {
            task.state = .active
            task.nextRunAt = task.trigger.nextEligibleRun(
                after: current,
                calendarID: task.calendarID,
                dayType: task.calendarDayType,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL,
                defaultTimeZoneID: defaultTimeZoneProvider(),
                systemTimeZone: systemTimeZoneProvider()
            ).nextRunAt
        }
        task.updatedAt = current
        all[idx] = task
        persistTasks(all)
        return task
    }

    @discardableResult
    func deleteTask(idOrName: String) -> FeishuScheduledTask? {
        guard let target = findTask(matching: idOrName),
              let idx = store.tasks.firstIndex(where: { $0.id == target.id }) else {
            return nil
        }
        let current = now()
        var all = store.tasks
        let removed = all.remove(at: idx)
        let matchingActive = store.activeRuns.filter { $0.taskID == removed.id }
        if !matchingActive.isEmpty {
            let detail = L("Task deleted.")
            for activeRun in matchingActive {
                settleRunRecord(
                    activeRun: activeRun,
                    outcome: .interrupted,
                    detail: detail,
                    settledAt: current
                )
            }
            let remainingActive = store.activeRuns.filter { $0.taskID != removed.id }
            store.replaceActiveRuns(remainingActive)
            onRunsChanged?(store.runs)
        }
        persistTasks(all)
        return removed
    }

    func preview(for task: FeishuScheduledTask, at reference: Date? = nil) -> (nextRunAt: Date?, calendarCheck: FeishuCalendarCheck?) {
        task.trigger.nextEligibleRun(
            after: reference ?? now(),
            calendarID: task.calendarID,
            dayType: task.calendarDayType,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL,
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        )
    }

    func recentRuns(taskID: String? = nil, limit: Int = 20) -> [FeishuScheduleRunRecord] {
        let filtered: [FeishuScheduleRunRecord]
        if let rawQuery = taskID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawQuery.isEmpty {
            let needle = rawQuery.lowercased()
            let resolvedTaskID = findTask(matching: rawQuery)?.id.lowercased()
            filtered = store.runs.filter { run in
                let runTaskID = run.taskID.lowercased()
                if let resolvedTaskID, runTaskID == resolvedTaskID {
                    return true
                }
                if runTaskID == needle || runTaskID.hasPrefix(needle) {
                    return true
                }
                let runTaskName = run.taskName.lowercased()
                return runTaskName == needle || runTaskName.contains(needle)
            }
        } else {
            filtered = store.runs
        }
        return Array(filtered.prefix(max(1, min(limit, FeishuScheduleStore.maxPersistedRuns))))
    }

    /// 1-based execution count for the next dispatch of `taskID` (`task.stats.dispatched + 1`).
    func nextDispatchedRunNumber(for taskID: String) -> Int {
        guard let task = store.tasks.first(where: { $0.id == taskID }) else {
            return 1
        }
        return task.stats.dispatched + 1
    }

    // MARK: - Execution & Tick Loop

    func runTaskNow(idOrName: String, skipPrecondition: Bool = false) async -> FeishuScheduleRunRecord? {
        let current = now()
        await evaluateActiveRuns(at: current)
        guard let task = findTask(matching: idOrName) else { return nil }
        if hasActiveRun(for: task.id) || inFlightTaskIDs.contains(task.id) {
            return recordManualOverlapSkip(for: task, at: now())
        }
        return await execute(
            task: task,
            triggerKind: .manual,
            scheduledInstant: now(),
            skipPrecondition: skipPrecondition
        )
    }

    func tick(at overrideNow: Date? = nil) async {
        let current = overrideNow ?? now()
        markRetryableMissedAlertsReady()
        await evaluateActiveRuns(at: current)
        await evaluateIdleTabCleanup(at: current)
        if isStarted && autoCalendarFileURL != nil {
            await runScheduledCalendarAutoUpdateIfNeeded(at: current, force: false)
        }
        await evaluateCalendarExpiryReminders(at: current, force: false)

        var all = store.tasks
        var dueTasks: [(task: FeishuScheduledTask, fireAt: Date)] = []
        var mutated = false
        var runsMutated = false

        for idx in all.indices {
            var task = all[idx]
            guard task.state == .active else { continue }
            guard !inFlightTaskIDs.contains(task.id) else { continue }

            guard let scheduledAt = task.nextRunAt else {
                if fillMissingNextRun(for: &task, reference: current) {
                    all[idx] = task
                    mutated = true
                }
                continue
            }

            guard scheduledAt <= current else { continue }

            let slotKey = "\(task.id):\(Int(floor(scheduledAt.timeIntervalSince1970 / 60.0)))"
            if dispatchedSlots.contains(slotKey) {
                continue
            }

            // 1. Overlap: previous launchAgent execution is still active (dispatched, not settled/timed out).
            if hasActiveRun(for: task.id) {
                dispatchedSlots.insert(slotKey)
                trimDispatchedSlotsIfNeeded(keeping: slotKey)
                recordScheduledOverlapSkip(
                    for: &task,
                    scheduledAt: scheduledAt,
                    current: current
                )
                all[idx] = task
                mutated = true
                runsMutated = true
                continue
            }

            // 2. Missed window (recurring tasks only; one-shot tasks execute regardless of lateness).
            if !task.trigger.isOnce,
               let grace = catchUpGraceWindow(for: task.trigger, scheduledAt: scheduledAt),
               current.timeIntervalSince(scheduledAt) > grace {
                let record = recordMissedOccurrence(
                    for: &task,
                    scheduledAt: scheduledAt,
                    current: current
                )
                if task.missedAlert {
                    enqueueTickMissedAlert(
                        for: task,
                        record: record,
                        scheduledAt: scheduledAt,
                        recordedAt: current
                    )
                }
                all[idx] = task
                mutated = true
                runsMutated = true
                continue
            }

            // 3. Due within grace window (or one-shot): dispatch!
            dispatchedSlots.insert(slotKey)
            trimDispatchedSlotsIfNeeded(keeping: slotKey)
            dueTasks.append((task, scheduledAt))
        }

        if runsMutated {
            onRunsChanged?(store.runs)
        }
        if mutated {
            persistTasks(all)
        }

        for item in dueTasks {
            _ = await execute(
                task: item.task,
                triggerKind: .scheduled,
                scheduledInstant: item.fireAt,
                nowOverride: overrideNow
            )
        }

        if launchEligibleMissedAlertSends() {
            await Task.yield()
        }
    }

    @discardableResult
    private func execute(
        task: FeishuScheduledTask,
        triggerKind: FeishuScheduleRunRecord.TriggerKind,
        scheduledInstant: Date,
        nowOverride: Date? = nil,
        skipPrecondition: Bool = false
    ) async -> FeishuScheduleRunRecord {
        inFlightTaskIDs.insert(task.id)
        defer { inFlightTaskIDs.remove(task.id) }

        let startedAt = nowOverride ?? now()
        let calCheck: FeishuCalendarCheck?
        if triggerKind == .manual {
            calCheck = FeishuWorkCalendarRegistry.manualBypassCheck(
                calendarID: task.calendarID,
                dayType: task.calendarDayType,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL
            )
        } else {
            calCheck = FeishuWorkCalendarRegistry.checkForTask(
                calendarID: task.calendarID,
                dayType: task.calendarDayType,
                isOnceTrigger: task.trigger.isOnce,
                at: scheduledInstant,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL
            )
        }

        let isOutOfCoverageFailure = (triggerKind == .scheduled
            && calCheck?.status == .error
            && calCheck?.reason == .calendarOutOfCoverage)

        let result: DispatchResult
        if triggerKind == .scheduled, let calCheck, calCheck.status == .error {
            result = DispatchResult(
                outcome: .failed,
                detail: calCheck.localizedSummary
            )
        } else if triggerKind == .scheduled, let calCheck, calCheck.matches == false {
            result = DispatchResult(
                outcome: .skippedCalendar,
                detail: calCheck.localizedSummary
            )
        } else if !skipPrecondition, let precondition = task.precondition, precondition.enabled {
            let preconditionOutcome = await evaluatePrecondition(
                for: task,
                script: precondition.script,
                triggerKind: triggerKind,
                fireAt: scheduledInstant
            )
            switch preconditionOutcome {
            case .pass:
                result = await scheduledDispatcher(task, triggerKind, calCheck, scheduledInstant)
            case .skip(let detail):
                result = DispatchResult(outcome: .skippedPrecondition, detail: detail)
            case .failed(let detail):
                result = DispatchResult(outcome: .failed, detail: detail)
            }
        } else {
            result = await scheduledDispatcher(task, triggerKind, calCheck, scheduledInstant)
        }

        let finishedAt = nowOverride ?? now()
        let scheduledFor: Date? = (triggerKind == .scheduled) ? scheduledInstant : nil
        let completedAt: Date? = (result.outcome == .completed || result.outcome.isFailure) ? finishedAt : nil

        var all = store.tasks
        let taskIdx = all.firstIndex(where: { $0.id == task.id })
        var assignedRunNumber: Int? = nil
        var failureAlertTask: FeishuScheduledTask? = nil
        var outOfCoverageAlertContext: FeishuScheduleCalendarAlertContext? = nil

        if let idx = taskIdx {
            var updated = all[idx]
            switch result.outcome {
            case .dispatched:
                updated.stats.dispatched += 1
                assignedRunNumber = updated.stats.dispatched
            case .completed:
                updated.stats.dispatched += 1
                updated.stats.completed += 1
                updated.stats.consecutiveFailures = 0
                updated.stats.failureAlertSentAt = nil
                assignedRunNumber = updated.stats.dispatched
            case .failed, .timedOut, .interrupted:
                updated.stats.failed += 1
                updated.stats.consecutiveFailures += 1
            case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
                updated.stats.skipped += 1
            case .missed:
                updated.stats.missed += 1
                updated.stats.lastMissedAt = scheduledFor ?? finishedAt
            }

            if triggerKind == .scheduled, let calCheck {
                if isOutOfCoverageFailure {
                    if updated.stats.calendarOutOfCoverageAlertSentAt == nil {
                        let resolved = try? FeishuWorkCalendarRegistry.resolveDetailed(
                            calendarID: calCheck.calendar,
                            localFileURL: calendarFileURL,
                            autoFileURL: autoCalendarFileURL
                        )
                        let displayName = calCheck.displayNames?.localized.isEmpty == false
                            ? calCheck.displayNames!.localized
                            : calCheck.calendar
                        outOfCoverageAlertContext = FeishuScheduleCalendarAlertContext(
                            kind: .outOfCoverage,
                            calendarID: calCheck.calendar,
                            calendarDisplayName: displayName,
                            coverageEnd: resolved?.definition.coverage.end,
                            daysRemaining: nil,
                            affectedTasks: [updated],
                            outOfCoverageDate: calCheck.date,
                            autoUpdateEnabled: calendarAutoUpdateEnabledProvider(),
                            calendarSource: resolved?.source
                        )
                    }
                } else if calCheck.status == .working || calCheck.status == .rest {
                    updated.stats.calendarOutOfCoverageAlertSentAt = nil
                }
            }

            updated.lastRunAt = finishedAt
            updated.lastRunOutcome = result.outcome
            updated.lastRunSummary = result.detail
            updated.updatedAt = finishedAt
            if triggerKind == .scheduled {
                advanceSchedule(for: &updated, reference: max(finishedAt, scheduledInstant))
            }
            all[idx] = updated

            let threshold = max(1, failureAlertThresholdProvider())
            if result.outcome.isFailure,
               updated.stats.consecutiveFailures >= threshold,
               updated.stats.failureAlertSentAt == nil {
                failureAlertTask = updated
            }
        }

        let record = FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: startedAt,
            finishedAt: finishedAt,
            scheduledFor: scheduledFor,
            completedAt: completedAt,
            runNumber: assignedRunNumber,
            triggerKind: triggerKind,
            outcome: result.outcome,
            calendarCheck: calCheck,
            messageID: result.messageID,
            paneID: result.paneID,
            detail: result.detail
        )
        store.appendRun(record)
        onRunsChanged?(store.runs)

        if result.outcome == .dispatched && task.deliveryMode == .launchAgent {
            var updatedActive = store.activeRuns
            updatedActive.append(FeishuScheduleActiveRun(
                runID: record.id,
                taskID: task.id,
                taskName: task.name,
                paneID: result.paneID,
                messageID: result.messageID,
                startedAt: startedAt,
                dispatchedAt: finishedAt,
                scheduledFor: scheduledFor,
                triggerKind: triggerKind,
                runNumber: assignedRunNumber,
                hasObservedWorking: false,
                blockedSince: nil,
                blockedReminderSent: false
            ))
            store.replaceActiveRuns(updatedActive)
        } else if task.deliveryMode == .launchAgent,
                  result.outcome.isTabCleanupEligible,
                  let paneID = result.paneID {
            trackSettledTab(FeishuScheduleSettledTab(
                runID: record.id,
                taskID: task.id,
                rootMessageID: result.messageID,
                paneID: paneID,
                outcome: result.outcome,
                settledAt: finishedAt,
                lastActivityAt: finishedAt,
                missingSince: nil
            ))
        }

        if taskIdx != nil {
            persistTasks(all)
        }

        if let outOfCoverageAlertContext {
            await deliverOutOfCoverageAlertIfNeeded(
                outOfCoverageAlertContext,
                taskID: task.id,
                at: nowOverride ?? now()
            )
        }

        if let alertTask = failureAlertTask {
            let alertContext = makeFailureAlertContext(for: alertTask)
            await deliverFailureAlertIfNeeded(alertContext, at: nowOverride ?? now())
        }

        return record
    }

    // MARK: - Active Run Evaluation & Startup Reconciliation

    func evaluateActiveRuns(at overrideNow: Date? = nil) async {
        let current = overrideNow ?? now()
        guard !store.activeRuns.isEmpty else { return }

        var allTasks = store.tasks
        var remainingActive: [FeishuScheduleActiveRun] = []
        var activeChanged = false
        var tasksChanged = false
        var runsChanged = false
        var pendingBlockedReminders: [FeishuScheduleBlockedReminderContext] = []
        var pendingAlertTaskIDs: [String] = []

        let configuredMaxHours = maxRunHoursProvider()
        let maxRunDuration: TimeInterval? = (configuredMaxHours.isFinite && configuredMaxHours > 0)
            ? configuredMaxHours * 3600.0
            : nil
        let threshold = max(1, failureAlertThresholdProvider())

        for var activeRun in store.activeRuns {
            var settledOutcome: FeishuScheduleRunRecord.Outcome? = nil
            var settledDetail = ""
            var isCurrentlyBlocked = false

            if let probe = paneActivityProbe {
                let probeResult: FeishuSchedulePaneActivityProbeResult
                if let paneID = activeRun.paneID {
                    probeResult = probe(paneID)
                } else {
                    probeResult = .unavailable(reason: L("Scheduled agent pane no longer exists."))
                }

                switch probeResult {
                case .awaitingAgent:
                    if !activeRun.hasObservedWorking,
                       agentStartupTimeout.isFinite,
                       agentStartupTimeout >= 0 {
                        let refDate = activeRun.dispatchedAt ?? activeRun.startedAt
                        if current.timeIntervalSince(refDate) >= agentStartupTimeout {
                            settledOutcome = .failed
                            settledDetail = L("Agent did not start.")
                        }
                    }
                case .unavailable(let reason):
                    settledOutcome = .failed
                    settledDetail = reason.isEmpty ? L("Scheduled agent pane no longer exists.") : reason
                case .activity(let state):
                    switch state {
                    case .working:
                        if !activeRun.hasObservedWorking {
                            activeRun.hasObservedWorking = true
                            activeChanged = true
                        }
                        if activeRun.blockedSince != nil {
                            activeRun.blockedSince = nil
                            activeChanged = true
                        }
                    case .done:
                        if activeRun.blockedSince != nil {
                            activeRun.blockedSince = nil
                            activeChanged = true
                        }
                        if activeRun.hasObservedWorking {
                            settledOutcome = .completed
                            settledDetail = L("Scheduled agent completed.")
                        }
                    case .idle:
                        if activeRun.blockedSince != nil {
                            activeRun.blockedSince = nil
                            activeChanged = true
                        }
                        if activeRun.hasObservedWorking {
                            settledOutcome = .completed
                            settledDetail = L("Scheduled agent completed.")
                        }
                    case .error:
                        settledOutcome = .failed
                        settledDetail = L("Scheduled agent reported an error.")
                    case .exited:
                        settledOutcome = .failed
                        settledDetail = L("Scheduled agent exited before completing the task.")
                    case .blocked:
                        isCurrentlyBlocked = true
                        if activeRun.blockedSince == nil {
                            activeRun.blockedSince = current
                            activeChanged = true
                        }
                    }
                }
            }

            if settledOutcome == nil,
               let maxRunDuration,
               current.timeIntervalSince(activeRun.startedAt) >= maxRunDuration {
                settledOutcome = .timedOut
                settledDetail = L(format: "Scheduled run timed out after %@ hours.", Self.formatHours(configuredMaxHours))
            }

            if let outcome = settledOutcome {
                activeChanged = true
                runsChanged = true
                settleRunRecord(activeRun: activeRun, outcome: outcome, detail: settledDetail, settledAt: current)
                if let paneID = activeRun.paneID, outcome.isTabCleanupEligible {
                    let rootMsgID = activeRun.messageID ?? store.runs.first(where: { $0.id == activeRun.runID })?.messageID
                    trackSettledTab(FeishuScheduleSettledTab(
                        runID: activeRun.runID,
                        taskID: activeRun.taskID,
                        rootMessageID: rootMsgID,
                        paneID: paneID,
                        outcome: outcome,
                        settledAt: current,
                        lastActivityAt: current
                    ))
                }
                if let idx = allTasks.firstIndex(where: { $0.id == activeRun.taskID }) {
                    applySettlementToTask(
                        &allTasks[idx],
                        outcome: outcome,
                        detail: settledDetail,
                        settledAt: current
                    )
                    tasksChanged = true
                    if outcome.isFailure,
                       allTasks[idx].stats.consecutiveFailures >= threshold,
                       allTasks[idx].stats.failureAlertSentAt == nil,
                       !pendingAlertTaskIDs.contains(allTasks[idx].id) {
                        pendingAlertTaskIDs.append(allTasks[idx].id)
                    }
                }
                continue
            }

            if isCurrentlyBlocked,
               !activeRun.blockedReminderSent,
               let blockedSince = activeRun.blockedSince,
               current.timeIntervalSince(blockedSince) >= blockedReminderThreshold,
               let task = allTasks.first(where: { $0.id == activeRun.taskID }) {
                pendingBlockedReminders.append(FeishuScheduleBlockedReminderContext(
                    task: task,
                    activeRun: activeRun,
                    blockedDuration: current.timeIntervalSince(blockedSince)
                ))
            }

            remainingActive.append(activeRun)
        }

        if activeChanged {
            store.replaceActiveRuns(remainingActive)
        }
        if runsChanged {
            onRunsChanged?(store.runs)
        }
        if tasksChanged {
            persistTasks(allTasks)
        }

        for reminder in pendingBlockedReminders {
            await deliverBlockedReminderIfNeeded(reminder)
        }
        for taskID in pendingAlertTaskIDs {
            if let freshTask = store.tasks.first(where: { $0.id == taskID }),
               freshTask.stats.consecutiveFailures >= threshold,
               freshTask.stats.failureAlertSentAt == nil {
                let context = makeFailureAlertContext(for: freshTask)
                await deliverFailureAlertIfNeeded(context, at: overrideNow ?? now())
            }
        }
    }

    private func evaluatePrecondition(
        for task: FeishuScheduledTask,
        script: String,
        triggerKind: FeishuScheduleRunRecord.TriggerKind,
        fireAt: Date
    ) async -> FeishuSchedulePreconditionResult {
        if let customEvaluator = preconditionEvaluator {
            return await customEvaluator(task, triggerKind, fireAt)
        }
        return await FeishuSchedulePreconditionRunner.run(
            script: script,
            workingDirectory: task.workingDirectory,
            taskID: task.id,
            taskName: task.name,
            fireAt: fireAt,
            triggerKind: triggerKind,
            timeZoneID: runtimeTimeZoneIdentifier(for: task),
            timeout: preconditionTimeout,
            maxOutputBytes: preconditionMaxOutputBytes
        )
    }

    /// Scans currently live panes and reclaims scheduler-created tabs whose topic binding
    /// (`scheduledTaskID` + `rootMessageID`) matches a settled run record (or existing persisted entry).
    /// Ordinary sessions without `scheduledTaskID` are never claimed (except silent persisted entries
    /// matched strictly by `restoredFromPaneID` when `rootMessageID == nil`).
    @discardableResult
    func reclaimSettledTabs(at overrideNow: Date? = nil, persist: Bool = true) -> Bool {
        guard let provider = liveScheduledPaneProvider else { return false }
        let candidates = provider()
        guard !candidates.isEmpty else { return false }
        var changed = false

        for candidate in candidates {
            if hasActiveRun(forPaneID: candidate.paneID) {
                continue
            }

            var matchedByTopic = false
            let trimmedTaskID = candidate.scheduledTaskID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedTaskID.isEmpty {
                var rootIDs: [String] = []
                let primaryRoot = candidate.rootMessageID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !primaryRoot.isEmpty {
                    rootIDs.append(primaryRoot)
                }
                for extra in candidate.allRootMessageIDs {
                    let trimmed = extra.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !rootIDs.contains(trimmed) {
                        rootIDs.append(trimmed)
                    }
                }
                if !rootIDs.isEmpty {
                    let matchingRun = store.runs.first { run in
                        guard run.taskID == trimmedTaskID,
                              let runMsg = run.messageID?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !runMsg.isEmpty else {
                            return false
                        }
                        return rootIDs.contains(runMsg)
                    }

                    if let matchingRun {
                        matchedByTopic = true
                        guard matchingRun.outcome.isTabCleanupEligible else { continue }
                        guard !store.activeRuns.contains(where: { $0.runID == matchingRun.id }) else { continue }

                        let resolvedRoot = matchingRun.messageID?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let canonicalRoot = (resolvedRoot?.isEmpty == false) ? resolvedRoot : primaryRoot

                        let existingIdx = settledTabs.firstIndex(where: { existing in
                            existing.runID == matchingRun.id
                                || (existing.taskID == trimmedTaskID
                                    && existing.rootMessageID.map { rootIDs.contains($0) } == true)
                        }) ?? settledTabs.firstIndex(where: {
                            $0.paneID == candidate.paneID && $0.taskID == trimmedTaskID
                        })

                        if let idx = existingIdx {
                            var updated = settledTabs[idx]
                            let before = updated
                            updated.paneID = candidate.paneID
                            if updated.rootMessageID == nil || updated.rootMessageID?.isEmpty == true {
                                updated.rootMessageID = canonicalRoot
                            }
                            updated.outcome = matchingRun.outcome
                            updated.missingSince = nil
                            if updated != before {
                                settledTabs[idx] = updated
                                changed = true
                            }
                            let keptRunID = updated.runID
                            let countBeforeDedup = settledTabs.count
                            settledTabs.removeAll { other in
                                other.runID != keptRunID
                                    && (other.paneID == candidate.paneID
                                        || other.runID == matchingRun.id
                                        || (other.taskID == trimmedTaskID
                                            && other.rootMessageID.map { rootIDs.contains($0) } == true))
                            }
                            if settledTabs.count != countBeforeDedup {
                                changed = true
                            }
                        } else {
                            let baseline = matchingRun.completedAt ?? matchingRun.finishedAt
                            let created = FeishuScheduleSettledTab(
                                runID: matchingRun.id,
                                taskID: matchingRun.taskID,
                                rootMessageID: canonicalRoot,
                                paneID: candidate.paneID,
                                outcome: matchingRun.outcome,
                                settledAt: baseline,
                                lastActivityAt: baseline,
                                missingSince: nil
                            )
                            settledTabs.removeAll { $0.paneID == candidate.paneID || $0.runID == created.runID }
                            settledTabs.append(created)
                            if settledTabs.count > Self.maxPersistedSettledTabs {
                                settledTabs.removeFirst(settledTabs.count - Self.maxPersistedSettledTabs)
                            }
                            changed = true
                        }
                    } else if let idx = settledTabs.firstIndex(where: { existing in
                        existing.taskID == trimmedTaskID
                            && existing.outcome.isTabCleanupEligible
                            && existing.rootMessageID.map { rootIDs.contains($0) } == true
                            && !store.activeRuns.contains(where: { $0.runID == existing.runID })
                    }) {
                        matchedByTopic = true
                        var updated = settledTabs[idx]
                        let before = updated
                        updated.paneID = candidate.paneID
                        updated.missingSince = nil
                        if updated != before {
                            settledTabs[idx] = updated
                            changed = true
                        }
                        let keptRunID = updated.runID
                        let countBeforeDedup = settledTabs.count
                        settledTabs.removeAll { $0.runID != keptRunID && $0.paneID == candidate.paneID }
                        if settledTabs.count != countBeforeDedup {
                            changed = true
                        }
                    }
                }
            }
            if !matchedByTopic,
               let prevID = candidate.restoredFromPaneID,
               let idx = settledTabs.firstIndex(where: { existing in
                   existing.paneID == prevID
                       && existing.outcome.isTabCleanupEligible
                       && !store.activeRuns.contains(where: { $0.runID == existing.runID })
               }) {
                var updated = settledTabs[idx]
                let before = updated
                updated.paneID = candidate.paneID
                updated.missingSince = nil
                if updated != before {
                    settledTabs[idx] = updated
                    changed = true
                }
                let keptRunID = updated.runID
                let countBeforeDedup = settledTabs.count
                settledTabs.removeAll { $0.runID != keptRunID && $0.paneID == candidate.paneID }
                if settledTabs.count != countBeforeDedup {
                    changed = true
                }
            }
        }

        if changed && persist {
            persistSettledTabsImmediately(at: overrideNow ?? now(), includesActivityFlush: false)
        }
        return changed
    }

    /// Evaluates settled scheduler-created tabs and closes any single-pane, non-busy tab whose
    /// idle duration since its qualifying baseline activity meets the task or global idle-close threshold.
    func evaluateIdleTabCleanup(at overrideNow: Date? = nil) async {
        let current = overrideNow ?? now()
        var structuralChange = reclaimSettledTabs(at: current, persist: false)
        guard !settledTabs.isEmpty,
              let inspector = tabCleanupInspector else {
            if structuralChange {
                persistSettledTabsImmediately(at: current, includesActivityFlush: false)
            }
            return
        }

        let defaultHours = tabIdleCloseHoursProvider()
        let missingExpiry = max(0, missingSettledTabExpiryInterval)
        let graceInterval = max(0, restoredPaneOutputGraceInterval)
        let candidateRunIDs = settledTabs.map(\.runID)
        var activityChanged = false

        for runID in candidateRunIDs {
            guard let idx = settledTabs.firstIndex(where: { $0.runID == runID }) else { continue }
            var entry = settledTabs[idx]
            if hasActiveRun(forPaneID: entry.paneID)
                || store.activeRuns.contains(where: { $0.runID == entry.runID }) {
                continue
            }

            guard let snapshot = inspector(entry.paneID) else {
                if let missingSince = entry.missingSince {
                    if current.timeIntervalSince(missingSince) >= missingExpiry {
                        settledTabs.remove(at: idx)
                        structuralChange = true
                    }
                } else {
                    settledTabs[idx].missingSince = current
                    structuralChange = true
                }
                continue
            }

            if entry.missingSince != nil {
                settledTabs[idx].missingSince = nil
                entry.missingSince = nil
                structuralChange = true
            }

            let effectiveActivity = FeishuScheduleTabCleanup.effectiveLastActivityAt(
                persistedLastActivityAt: entry.lastActivityAt,
                snapshot: snapshot,
                now: current,
                restoreGraceInterval: graceInterval
            )
            if effectiveActivity > entry.lastActivityAt {
                settledTabs[idx].lastActivityAt = effectiveActivity
                entry.lastActivityAt = effectiveActivity
                activityChanged = true
            }

            let taskOverride = store.tasks.first(where: { $0.id == entry.taskID })?.tabIdleCloseHours
            let decision = FeishuScheduleTabCleanup.evaluate(FeishuScheduleTabCleanupInput(
                runOutcome: entry.outcome,
                isSchedulerCreatedPane: true,
                paneCountInTab: snapshot.paneCountInTab,
                activityState: snapshot.activityState,
                lastActivityAt: effectiveActivity,
                now: current,
                taskTabIdleCloseHours: taskOverride,
                defaultTabIdleCloseHours: defaultHours,
                isAwaitingRestoreStabilization: snapshot.isAwaitingRestoreStabilization,
                hasBusyForegroundProcess: snapshot.hasBusyForegroundProcess
            ))
            if decision.shouldClose, let closer = tabCloser {
                let closed = await closer(entry.paneID)
                if closed {
                    settledTabs.removeAll { $0.runID == runID || $0.paneID == entry.paneID }
                    structuralChange = true
                }
            }
        }

        if structuralChange {
            persistSettledTabsImmediately(
                at: current,
                includesActivityFlush: activityChanged || hasPendingSettledTabsPersist
            )
        } else if activityChanged || hasPendingSettledTabsPersist {
            if activityChanged {
                hasPendingSettledTabsPersist = true
            }
            let interval = max(0, settledTabsActivityPersistInterval)
            let isDue: Bool
            if let lastWrite = lastSettledTabsActivityPersistAt {
                isDue = current.timeIntervalSince(lastWrite) >= interval
            } else {
                isDue = true
            }
            if isDue {
                persistSettledTabsImmediately(at: current, includesActivityFlush: true)
            }
        }
    }

    private func reconcileStartupState(at current: Date) -> [FeishuScheduleFailureAlertContext] {
        var allTasks = store.tasks
        var tasksChanged = false
        var runsChanged = false
        var pendingAlertTaskIDs: [String] = []
        let threshold = max(1, failureAlertThresholdProvider())

        // 1. Reconcile persisted active runs: keep live restored bindings, mark unreachable runs interrupted.
        if !store.activeRuns.isEmpty {
            var remainingActive: [FeishuScheduleActiveRun] = []
            var activeChanged = false

            for var activeRun in store.activeRuns {
                var keepActive = false
                if let paneID = activeRun.paneID, let probe = paneActivityProbe {
                    switch probe(paneID) {
                    case .activity(let state) where state != .exited:
                        keepActive = true
                        if state == .working && !activeRun.hasObservedWorking {
                            activeRun.hasObservedWorking = true
                            activeChanged = true
                        }
                    case .awaitingAgent:
                        let refDate = activeRun.dispatchedAt ?? activeRun.startedAt
                        if current.timeIntervalSince(refDate) < agentStartupTimeout {
                            keepActive = true
                        }
                    default:
                        break
                    }
                }

                if keepActive {
                    remainingActive.append(activeRun)
                } else {
                    activeChanged = true
                    runsChanged = true
                    let detail = L("Interrupted when Fugue restarted.")
                    settleRunRecord(activeRun: activeRun, outcome: .interrupted, detail: detail, settledAt: current)
                    if let paneID = activeRun.paneID {
                        let rootMsgID = activeRun.messageID ?? store.runs.first(where: { $0.id == activeRun.runID })?.messageID
                        trackSettledTab(FeishuScheduleSettledTab(
                            runID: activeRun.runID,
                            taskID: activeRun.taskID,
                            rootMessageID: rootMsgID,
                            paneID: paneID,
                            outcome: .interrupted,
                            settledAt: current,
                            lastActivityAt: current
                        ))
                    }
                    if let idx = allTasks.firstIndex(where: { $0.id == activeRun.taskID }) {
                        applySettlementToTask(
                            &allTasks[idx],
                            outcome: .interrupted,
                            detail: detail,
                            settledAt: current
                        )
                        tasksChanged = true
                        if allTasks[idx].stats.consecutiveFailures >= threshold,
                           allTasks[idx].stats.failureAlertSentAt == nil,
                           !pendingAlertTaskIDs.contains(allTasks[idx].id) {
                            pendingAlertTaskIDs.append(allTasks[idx].id)
                        }
                    }
                }
            }

            if activeChanged {
                store.replaceActiveRuns(remainingActive)
            }
        }

        // 1b. Reclaim any already-restored scheduled tabs into persisted idle-cleanup tracking.
        _ = reclaimSettledTabs(at: current, persist: true)

        // 2. Reconcile overdue tasks: fast-forward recurring tasks past grace window with one `.missed` entry;
        //    keep one-shot tasks (they fire no matter how late) and recurring tasks still within grace window.
        var startupMissedItems: [(key: String, item: FeishuScheduleMissedAlertItem)] = []
        for idx in allTasks.indices {
            guard allTasks[idx].state == .active else { continue }
            var task = allTasks[idx]
            guard let scheduledAt = task.nextRunAt else {
                if fillMissingNextRun(for: &task, reference: current) {
                    allTasks[idx] = task
                    tasksChanged = true
                }
                continue
            }
            guard scheduledAt <= current else { continue }
            guard !task.trigger.isOnce else { continue }
            guard !hasActiveRun(for: task.id) else { continue }
            if let grace = catchUpGraceWindow(for: task.trigger, scheduledAt: scheduledAt),
               current.timeIntervalSince(scheduledAt) > grace {
                let record = recordMissedOccurrence(for: &task, scheduledAt: scheduledAt, current: current)
                if task.missedAlert {
                    let key = resolvedMissedAlertDestinationKey(for: task)
                    startupMissedItems.append((
                        key: key,
                        item: FeishuScheduleMissedAlertItem(
                            runID: record.id,
                            task: task,
                            scheduledFor: scheduledAt,
                            nextRunAt: task.nextRunAt,
                            recordedAt: current
                        )
                    ))
                }
                allTasks[idx] = task
                tasksChanged = true
                runsChanged = true
            }
        }

        if !startupMissedItems.isEmpty {
            enqueueStartupMissedAlerts(startupMissedItems)
        }

        if runsChanged {
            onRunsChanged?(store.runs)
        }
        if tasksChanged {
            persistTasks(allTasks)
        }

        return pendingAlertTaskIDs.compactMap { taskID in
            guard let task = store.tasks.first(where: { $0.id == taskID }) else { return nil }
            return makeFailureAlertContext(for: task)
        }
    }

    private func fillMissingNextRuns(reference: Date) {
        var all = store.tasks
        var changed = false
        for idx in all.indices {
            guard all[idx].state == .active, all[idx].nextRunAt == nil else { continue }
            if fillMissingNextRun(for: &all[idx], reference: reference) {
                changed = true
            }
        }
        if changed {
            persistTasks(all)
        }
    }

    private func fillMissingNextRun(for task: inout FeishuScheduledTask, reference: Date) -> Bool {
        if case .once(let at) = task.trigger {
            if task.nextRunAt != at {
                task.nextRunAt = at
                return true
            }
            return false
        }
        let next = task.trigger.nextEligibleRun(
            after: reference,
            calendarID: task.calendarID,
            dayType: task.calendarDayType,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL,
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        ).nextRunAt
        if next != task.nextRunAt {
            task.nextRunAt = next
            return true
        }
        return false
    }

    private func advanceSchedule(for task: inout FeishuScheduledTask, reference: Date) {
        if task.trigger.isOnce {
            task.state = .completed
            task.nextRunAt = nil
        } else {
            task.nextRunAt = task.trigger.nextEligibleRun(
                after: reference,
                calendarID: task.calendarID,
                dayType: task.calendarDayType,
                localFileURL: calendarFileURL,
                autoFileURL: autoCalendarFileURL,
                defaultTimeZoneID: defaultTimeZoneProvider(),
                systemTimeZone: systemTimeZoneProvider()
            ).nextRunAt
        }
    }

    private func recordScheduledOverlapSkip(
        for task: inout FeishuScheduledTask,
        scheduledAt: Date,
        current: Date
    ) {
        let detail = L("Skipped because the previous run is still in progress.")
        let record = FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: current,
            finishedAt: current,
            scheduledFor: scheduledAt,
            completedAt: nil,
            runNumber: nil,
            triggerKind: .scheduled,
            outcome: .skippedOverlap,
            detail: detail
        )
        store.appendRun(record)

        task.stats.skipped += 1
        task.lastRunAt = current
        task.lastRunOutcome = .skippedOverlap
        task.lastRunSummary = detail
        task.updatedAt = current
        advanceSchedule(for: &task, reference: max(current, scheduledAt))
    }

    private func recordManualOverlapSkip(for task: FeishuScheduledTask, at current: Date) -> FeishuScheduleRunRecord {
        let detail = L("Skipped because the previous run is still in progress.")
        let record = FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: current,
            finishedAt: current,
            scheduledFor: nil,
            completedAt: nil,
            runNumber: nil,
            triggerKind: .manual,
            outcome: .skippedOverlap,
            detail: detail
        )
        store.appendRun(record)
        onRunsChanged?(store.runs)

        var all = store.tasks
        if let idx = all.firstIndex(where: { $0.id == task.id }) {
            all[idx].stats.skipped += 1
            all[idx].lastRunAt = current
            all[idx].lastRunOutcome = .skippedOverlap
            all[idx].lastRunSummary = detail
            all[idx].updatedAt = current
            persistTasks(all)
        }
        return record
    }

    @discardableResult
    private func recordMissedOccurrence(
        for task: inout FeishuScheduledTask,
        scheduledAt: Date,
        current: Date
    ) -> FeishuScheduleRunRecord {
        let formattedScheduled = FeishuScheduleTrigger.formatLocalTimestamp(scheduledAt)
        let detail = L(format: "Missed scheduled fire time %@ (exceeded catch-up window).", formattedScheduled)
        let record = FeishuScheduleRunRecord(
            taskID: task.id,
            taskName: task.name,
            startedAt: current,
            finishedAt: current,
            scheduledFor: scheduledAt,
            completedAt: nil,
            runNumber: nil,
            triggerKind: .scheduled,
            outcome: .missed,
            detail: detail
        )
        store.appendRun(record)

        task.stats.missed += 1
        task.stats.lastMissedAt = scheduledAt
        task.nextRunAt = task.trigger.nextEligibleRun(
            after: current,
            calendarID: task.calendarID,
            dayType: task.calendarDayType,
            localFileURL: calendarFileURL,
            autoFileURL: autoCalendarFileURL,
            defaultTimeZoneID: defaultTimeZoneProvider(),
            systemTimeZone: systemTimeZoneProvider()
        ).nextRunAt
        task.updatedAt = current
        return record
    }

    private func settleRunRecord(
        activeRun: FeishuScheduleActiveRun,
        outcome: FeishuScheduleRunRecord.Outcome,
        detail: String,
        settledAt: Date
    ) {
        let updated = store.updateRun(id: activeRun.runID) { record in
            record.outcome = outcome
            record.completedAt = settledAt
            record.finishedAt = settledAt
            record.detail = detail
        }
        if updated == nil {
            store.appendRun(FeishuScheduleRunRecord(
                id: activeRun.runID,
                taskID: activeRun.taskID,
                taskName: activeRun.taskName,
                startedAt: activeRun.startedAt,
                finishedAt: settledAt,
                scheduledFor: activeRun.scheduledFor,
                completedAt: settledAt,
                runNumber: activeRun.runNumber,
                triggerKind: activeRun.triggerKind,
                outcome: outcome,
                messageID: activeRun.messageID,
                paneID: activeRun.paneID,
                detail: detail
            ))
        }
    }

    private func applySettlementToTask(
        _ task: inout FeishuScheduledTask,
        outcome: FeishuScheduleRunRecord.Outcome,
        detail: String,
        settledAt: Date
    ) {
        switch outcome {
        case .completed:
            task.stats.completed += 1
            task.stats.consecutiveFailures = 0
            task.stats.failureAlertSentAt = nil
        case .failed, .timedOut, .interrupted:
            task.stats.failed += 1
            task.stats.consecutiveFailures += 1
        case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
            task.stats.skipped += 1
        case .missed:
            task.stats.missed += 1
            task.stats.lastMissedAt = settledAt
        case .dispatched:
            break
        }
        task.lastRunAt = settledAt
        task.lastRunOutcome = outcome
        task.lastRunSummary = detail
        task.updatedAt = settledAt
    }

    private func makeFailureAlertContext(for task: FeishuScheduledTask) -> FeishuScheduleFailureAlertContext {
        let threshold = max(1, failureAlertThresholdProvider())
        let recentFailures = Array(
            store.runs
                .filter { $0.taskID == task.id && $0.outcome.isFailure }
                .prefix(3)
        )
        return FeishuScheduleFailureAlertContext(
            task: task,
            consecutiveFailures: task.stats.consecutiveFailures,
            threshold: threshold,
            recentFailures: recentFailures
        )
    }

    private func deliverFailureAlertIfNeeded(_ context: FeishuScheduleFailureAlertContext, at alertTime: Date) async {
        guard let sender = failureAlertSender else { return }
        let sent = await sender(context)
        guard sent else { return }
        var all = store.tasks
        guard let idx = all.firstIndex(where: { $0.id == context.task.id }) else { return }
        let threshold = max(1, failureAlertThresholdProvider())
        guard all[idx].stats.consecutiveFailures >= threshold else { return }
        all[idx].stats.failureAlertSentAt = alertTime
        all[idx].updatedAt = alertTime
        persistTasks(all)
    }

    private func deliverOutOfCoverageAlertIfNeeded(
        _ context: FeishuScheduleCalendarAlertContext,
        taskID: String,
        at alertTime: Date
    ) async {
        guard let sender = calendarAlertSender else { return }
        let sent = await sender(context)
        guard sent else { return }
        var all = store.tasks
        guard let idx = all.firstIndex(where: { $0.id == taskID }) else { return }
        all[idx].stats.calendarOutOfCoverageAlertSentAt = alertTime
        all[idx].updatedAt = alertTime
        persistTasks(all)
    }

    private func deliverBlockedReminderIfNeeded(_ context: FeishuScheduleBlockedReminderContext) async {
        guard let sender = blockedReminderSender else { return }
        let sent = await sender(context)
        guard sent else { return }
        var updatedActive = store.activeRuns
        guard let idx = updatedActive.firstIndex(where: { $0.runID == context.activeRun.runID }) else { return }
        updatedActive[idx].blockedReminderSent = true
        store.replaceActiveRuns(updatedActive)
    }

    private func resolvedMissedAlertDestinationKey(for task: FeishuScheduledTask) -> String {
        if let custom = missedAlertDestinationKeyProvider {
            return custom(task)
        }
        return task.target.resolved(defaultTarget: defaultTargetProvider()).jsonValue
    }

    private func enqueueTickMissedAlert(
        for task: FeishuScheduledTask,
        record: FeishuScheduleRunRecord,
        scheduledAt: Date,
        recordedAt: Date
    ) {
        let key = resolvedMissedAlertDestinationKey(for: task)
        let item = FeishuScheduleMissedAlertItem(
            runID: record.id,
            task: task,
            scheduledFor: scheduledAt,
            nextRunAt: task.nextRunAt,
            recordedAt: recordedAt
        )
        let context = FeishuScheduleMissedAlertContext(
            source: .tick,
            items: [item],
            destinationKey: key
        )
        pendingMissedAlerts.append(PendingMissedAlert(
            id: record.id,
            context: context
        ))
    }

    private func enqueueStartupMissedAlerts(_ entries: [(key: String, item: FeishuScheduleMissedAlertItem)]) {
        var orderedKeys: [String] = []
        var grouped: [String: [FeishuScheduleMissedAlertItem]] = [:]
        for entry in entries {
            if grouped[entry.key] == nil {
                orderedKeys.append(entry.key)
            }
            grouped[entry.key, default: []].append(entry.item)
        }
        for key in orderedKeys {
            guard let items = grouped[key], !items.isEmpty else { continue }
            let context = FeishuScheduleMissedAlertContext(
                source: .startupReconciliation,
                items: items,
                destinationKey: key
            )
            pendingMissedAlerts.append(PendingMissedAlert(
                id: "startup-\(UUID().uuidString.lowercased())",
                context: context
            ))
        }
    }

    private func markRetryableMissedAlertsReady() {
        for idx in pendingMissedAlerts.indices {
            if !pendingMissedAlerts[idx].inFlight && pendingMissedAlerts[idx].awaitingNextTickRetry {
                pendingMissedAlerts[idx].awaitingNextTickRetry = false
            }
        }
    }

    @discardableResult
    private func launchEligibleMissedAlertSends() -> Bool {
        guard let sender = missedAlertSender else {
            pendingMissedAlerts.removeAll()
            return false
        }
        var launchedAny = false
        for idx in pendingMissedAlerts.indices {
            guard !pendingMissedAlerts[idx].inFlight,
                  !pendingMissedAlerts[idx].awaitingNextTickRetry,
                  pendingMissedAlerts[idx].attempts < Self.maxMissedAlertSendAttempts else {
                continue
            }
            pendingMissedAlerts[idx].inFlight = true
            pendingMissedAlerts[idx].attempts += 1
            let entryID = pendingMissedAlerts[idx].id
            let context = pendingMissedAlerts[idx].context
            launchedAny = true

            let task = Task { @MainActor [weak self] in
                let sent = await sender(context)
                guard let self, !Task.isCancelled else { return }
                self.handleMissedAlertSendResult(id: entryID, sent: sent)
            }
            missedAlertTasks[entryID] = task
        }
        return launchedAny
    }

    private func handleMissedAlertSendResult(id: String, sent: Bool) {
        missedAlertTasks.removeValue(forKey: id)
        guard let idx = pendingMissedAlerts.firstIndex(where: { $0.id == id }) else { return }
        if sent {
            pendingMissedAlerts.remove(at: idx)
            return
        }
        if pendingMissedAlerts[idx].attempts >= Self.maxMissedAlertSendAttempts {
            let abandoned = pendingMissedAlerts.remove(at: idx)
            abandonedMissedAlertCount += 1
            let taskNames = abandoned.context.items.map(\.task.name).joined(separator: ", ")
            FeishuBridgeLogger.lifecycle.warning(
                "Giving up missed-execution alert after \(abandoned.attempts, privacy: .public) failed attempts (source=\(abandoned.context.source.rawValue, privacy: .public), tasks=\(abandoned.context.items.count, privacy: .public), names=\(taskNames, privacy: .private))"
            )
        } else {
            pendingMissedAlerts[idx].inFlight = false
            pendingMissedAlerts[idx].awaitingNextTickRetry = true
        }
    }

    private func trimDispatchedSlotsIfNeeded(keeping slotKey: String) {
        if dispatchedSlots.count > 1024 {
            dispatchedSlots.removeAll()
            dispatchedSlots.insert(slotKey)
        }
    }

    private static func formatHours(_ hours: Double) -> String {
        if hours.rounded() == hours {
            return String(Int(hours))
        }
        return String(hours)
    }

    private func persistTasks(_ updated: [FeishuScheduledTask]) {
        store.replaceTasks(updated)
        onTasksChanged?(updated)
    }

    enum LocalScheduleError: LocalizedError, Equatable {
        case emptyPrompt
        case promptTooLarge(bytes: Int, maxBytes: Int)
        case emptyName
        case invalidTimeZone(String)
        case timeZoneUnsupportedForNonCron
        case calendarUnsupportedForOnce
        case invalidCalendar(String)
        case invalidGroupTarget(String)
        case groupTargetRejected(String)
        case invalidDefaultTarget
        case emptyTitleTemplate
        case emptyPreconditionScript
        case preconditionTooLarge(bytes: Int, maxBytes: Int)
        case missingPreconditionForToggle
        case invalidTabIdleCloseHours
        case invalidMaxRunHours
        case invalidFailureAlertThreshold
        case taskNotFound(String)
        case emptyUpdate
        case taskInFlight(String)

        var errorDescription: String? {
            switch self {
            case .emptyPrompt:
                return L("Schedule prompt cannot be empty.")
            case .promptTooLarge(_, let maxBytes):
                return L(format: "Schedule prompt exceeds the %d KiB size limit.", maxBytes / 1024)
            case .emptyName:
                return L("Schedule name cannot be empty.")
            case .invalidTimeZone(let tz):
                return L(format: "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", tz)
            case .timeZoneUnsupportedForNonCron:
                return L("--tz can only be set on cron schedules.")
            case .calendarUnsupportedForOnce:
                return L("Work calendars cannot be combined with one-shot schedules.")
            case .invalidCalendar(let id):
                return L(format: "Unknown or invalid work calendar: %@", id)
            case .invalidGroupTarget(let raw):
                return L(format: "Group target chat ID must start with oc_: %@", raw)
            case .groupTargetRejected(let reason):
                return reason
            case .invalidDefaultTarget:
                return L("Global default schedule target must be direct (dm) or a group chat ID (oc_…).")
            case .emptyTitleTemplate:
                return L("Global default title template cannot be empty.")
            case .emptyPreconditionScript:
                return L("Precondition script cannot be empty.")
            case .preconditionTooLarge(_, let maxBytes):
                return L(format: "Precondition script exceeds the %d KiB size limit.", maxBytes / 1024)
            case .missingPreconditionForToggle:
                return L("Cannot toggle precondition enabled state because this task has no precondition script.")
            case .invalidTabIdleCloseHours:
                return L("Tab idle close hours must be a non-negative number (0 disables auto-close).")
            case .invalidMaxRunHours:
                return L("Max run hours must be a positive number.")
            case .invalidFailureAlertThreshold:
                return L("Failure alert threshold must be an integer greater than or equal to 1.")
            case .taskNotFound(let query):
                return L(format: "No scheduled task matched '%@'.", query)
            case .emptyUpdate:
                return L("Specify at least one field to update.")
            case .taskInFlight(let name):
                return L(format: "Cannot update scheduled task '%@' while it is currently running.", name)
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
