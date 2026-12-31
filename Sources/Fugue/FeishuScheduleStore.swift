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

        var isSkipped: Bool {
            switch self {
            case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
                return true
            case .dispatched, .completed, .failed, .timedOut, .interrupted, .missed:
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

    private let defaults: UserDefaults
    private let fileURL: URL?
    private let runsFileURL: URL?
    private let activeRunsFileURL: URL?
    private let settledTabsFileURL: URL?
    private let calendarStateFileURL: URL?

    private(set) var tasks: [FeishuScheduledTask] = []
    private(set) var runs: [FeishuScheduleRunRecord] = []
    private(set) var activeRuns: [FeishuScheduleActiveRun] = []
    private(set) var settledTabs: [FeishuScheduleSettledTab] = []
    private(set) var calendarState: FeishuWorkCalendarState = .empty

    init(defaults: UserDefaults = .app, storageDirectoryURL: URL? = nil) {
        self.defaults = defaults
        if let dir = storageDirectoryURL {
            self.fileURL = dir.appendingPathComponent("feishu-schedules.json")
            self.runsFileURL = dir.appendingPathComponent("feishu-schedule-runs.json")
            self.activeRunsFileURL = dir.appendingPathComponent("feishu-schedule-active-runs.json")
            self.settledTabsFileURL = dir.appendingPathComponent("feishu-schedule-settled-tabs.json")
            self.calendarStateFileURL = dir.appendingPathComponent("feishu-work-calendar-state.json")
        } else if defaults === UserDefaults.standard {
            let base = FugueStateDirectory.effectiveHomeDirectoryURL()
                .appendingPathComponent("Library/Application Support/Fugue", isDirectory: true)
            self.fileURL = base.appendingPathComponent("feishu-schedules.json")
            self.runsFileURL = base.appendingPathComponent("feishu-schedule-runs.json")
            self.activeRunsFileURL = base.appendingPathComponent("feishu-schedule-active-runs.json")
            self.settledTabsFileURL = base.appendingPathComponent("feishu-schedule-settled-tabs.json")
            self.calendarStateFileURL = base.appendingPathComponent("feishu-work-calendar-state.json")
        } else {
            self.fileURL = nil
            self.runsFileURL = nil
            self.activeRunsFileURL = nil
            self.settledTabsFileURL = nil
            self.calendarStateFileURL = nil
        }
        load()
    }

    /// 1-based execution count for the next dispatch of `taskID` (`task.stats.dispatched + 1`).
    func nextDispatchedRunNumber(for taskID: String) -> Int {
        guard let task = tasks.first(where: { $0.id == taskID }) else {
            return 1
        }
        return task.stats.dispatched + 1
    }

    /// Shows fugue-server's tasks and runs (`feishu_schedules.v1`) without saving them: the
    /// server keeps them, and this app's own files stay as they were.
    func mirrorServerState(tasks: [FeishuScheduledTask], runs: [FeishuScheduleRunRecord]) {
        self.tasks = tasks
        self.runs = runs
    }

    func replaceActiveRuns(_ updated: [FeishuScheduleActiveRun]) {
        activeRuns = updated
        saveActiveRuns()
    }

    func replaceSettledTabs(_ updated: [FeishuScheduleSettledTab]) {
        settledTabs = updated
        saveSettledTabs()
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
        if let settledTabsFileURL {
            writeAtomic(data, to: settledTabsFileURL)
        } else {
            defaults.set(data, forKey: Self.settledTabsDefaultsKey)
        }
    }

    private func writeAtomic(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
