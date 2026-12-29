import Foundation
import FugueCodingAgents

/// Inputs to the pure idle tab auto-close decision function for settled scheduled-task runs.
struct FeishuScheduleTabCleanupInput: Equatable, Sendable {
    /// Final outcome of the settled scheduled run (`completed`, `failed`, `timedOut`, or `interrupted` qualify).
    var runOutcome: FeishuScheduleRunRecord.Outcome
    /// True only when the pane was created by the scheduler for this scheduled run.
    var isSchedulerCreatedPane: Bool
    /// Number of panes currently hosted in the tab containing this pane (must be exactly 1).
    var paneCountInTab: Int
    /// Current live activity state of the bound topic or pane (`working` and `blocked` block closing).
    var activityState: FeishuAgentActivityState?
    /// Effective baseline activity timestamp (persisted baseline combined with qualifying post-restore input/output).
    var lastActivityAt: Date
    /// Current evaluation timestamp.
    var now: Date
    /// Per-task override (`nil` inherits `defaultTabIdleCloseHours`; `0` disables auto-close).
    var taskTabIdleCloseHours: Double?
    /// Global default `FeishuBridgePreferences.scheduleTabIdleCloseHours` (`0` disables auto-close).
    var defaultTabIdleCloseHours: Double
    /// True while a session-restored pane still has a pending first-prompt resume command not yet typed.
    var isAwaitingRestoreStabilization: Bool = false
    /// True when the live foreground process is neither an idle interactive shell nor a recognized
    /// coding agent with an explicitly quiescent reported state (`idle`/`done`/`error`/`exited`).
    var hasBusyForegroundProcess: Bool = false
}

/// Decision produced by `FeishuScheduleTabCleanup.evaluate(_:)`.
enum FeishuScheduleTabCleanupDecision: Equatable, Sendable {
    case close
    case keep(Reason)

    enum Reason: Equatable, Sendable {
        case ineligibleOutcome
        case notSchedulerCreatedPane
        case tabHasMultiplePanes
        case restoring
        case disabled
        case busy(FeishuAgentActivityState)
        case busyForegroundProcess
        case notIdleLongEnough(remaining: TimeInterval)
    }

    var shouldClose: Bool {
        if case .close = self { return true }
        return false
    }
}

/// Live pane snapshot inspected by `FeishuScheduleEngine` when checking idle tab cleanup.
struct FeishuScheduleTabCleanupSnapshot: Equatable, Sendable {
    var paneCountInTab: Int
    var activityState: FeishuAgentActivityState?
    var lastActivityAt: Date
    /// Timestamp when this pane was reopened by `SessionRestore` (`nil` for panes created in this launch).
    var restoredAt: Date? = nil
    /// Timestamp of the last genuine user input delivered to this pane.
    var lastUserInputAt: Date? = nil
    /// Timestamp of the last genuine agent turn activity (working/blocked, or a new turn completing).
    var lastAgentActivityAt: Date? = nil
    /// Timestamp of the most recent PTY output batch received by this pane (diagnostic only; does not reset idle timers).
    var lastOutputAt: Date? = nil
    /// True while a session-restored pane is still waiting to type its first-prompt resume command.
    var isAwaitingRestoreStabilization: Bool = false
    /// True when the live foreground process is neither an idle interactive shell nor a recognized
    /// coding agent with an explicitly quiescent reported state.
    var hasBusyForegroundProcess: Bool = false
}

/// Live pane + topic-binding descriptor scanned by `FeishuScheduleEngine` to reclaim settled tabs after restarts.
struct FeishuScheduleLiveBoundPane: Equatable, Sendable {
    var paneID: UUID
    var scheduledTaskID: String?
    var rootMessageID: String
    var allRootMessageIDs: [String] = []
    var restoredFromPaneID: UUID? = nil
}

/// Tracks a scheduler-created pane whose scheduled run has settled (`completed` / `failed` / `timedOut` / `interrupted`)
/// and is now a candidate for idle tab auto-close. Persisted in `feishu-schedule-settled-tabs.json`.
struct FeishuScheduleSettledTab: Codable, Equatable, Identifiable, Sendable {
    var id: String { runID }
    var runID: String
    var taskID: String
    /// Feishu topic root message ID for this run, if any. Paired with `taskID`, survives repeated restarts.
    var rootMessageID: String? = nil
    var paneID: UUID
    var outcome: FeishuScheduleRunRecord.Outcome
    var settledAt: Date
    /// Last qualifying activity timestamp (persisted baseline for idle-close scheduling).
    var lastActivityAt: Date
    /// Timestamp when `paneID` was first observed missing; orphaned entries are pruned after the expiry window.
    var missingSince: Date? = nil

    init(
        runID: String,
        taskID: String,
        rootMessageID: String? = nil,
        paneID: UUID,
        outcome: FeishuScheduleRunRecord.Outcome,
        settledAt: Date,
        lastActivityAt: Date? = nil,
        missingSince: Date? = nil
    ) {
        self.runID = runID
        self.taskID = taskID
        let trimmedRoot = rootMessageID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootMessageID = (trimmedRoot?.isEmpty == false) ? trimmedRoot : nil
        self.paneID = paneID
        self.outcome = outcome
        self.settledAt = settledAt
        self.lastActivityAt = lastActivityAt ?? settledAt
        self.missingSince = missingSince
    }

    private enum CodingKeys: String, CodingKey {
        case runID
        case taskID
        case rootMessageID
        case paneID
        case outcome
        case settledAt
        case lastActivityAt
        case missingSince
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.runID = try container.decode(String.self, forKey: .runID)
        self.taskID = try container.decode(String.self, forKey: .taskID)
        let rawRoot = try? container.decodeIfPresent(String.self, forKey: .rootMessageID)
        let trimmedRoot = rawRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rootMessageID = (trimmedRoot?.isEmpty == false) ? trimmedRoot : nil
        self.paneID = try container.decode(UUID.self, forKey: .paneID)
        self.outcome = (try? container.decodeIfPresent(FeishuScheduleRunRecord.Outcome.self, forKey: .outcome)) ?? .completed
        let decodedSettledAt = try container.decode(Date.self, forKey: .settledAt)
        self.settledAt = decodedSettledAt
        self.lastActivityAt = (try? container.decodeIfPresent(Date.self, forKey: .lastActivityAt)) ?? decodedSettledAt
        self.missingSince = try? container.decodeIfPresent(Date.self, forKey: .missingSince)
    }
}

/// Pure, unit-testable rules deciding whether a settled scheduled-task tab should be closed.
enum FeishuScheduleTabCleanup {
    /// Default post-restore grace period (3 minutes) during which restore output noise does not reset idle timing.
    static let defaultRestoreOutputGraceInterval: TimeInterval = 3 * 60

    static func effectiveIdleCloseHours(
        taskOverride: Double?,
        globalDefault: Double
    ) -> Double {
        let chosen = taskOverride ?? globalDefault
        guard chosen.isFinite, chosen > 0 else { return 0 }
        return chosen
    }

    /// Computes the qualifying baseline activity timestamp for a settled tab.
    /// Only genuine usage advances the idle baseline:
    /// - active agent work (`working` / `blocked` -> `now`),
    /// - genuine user input (`lastUserInputAt`, including terminal typing/paste and Feishu replies),
    /// - genuine new agent turn activity (`lastAgentActivityAt`).
    /// Raw PTY output (`lastOutputAt`, such as TUI status-bar refreshes, clocks, or resize redraws)
    /// NEVER resets the idle timer.
    static func effectiveLastActivityAt(
        persistedLastActivityAt: Date,
        snapshot: FeishuScheduleTabCleanupSnapshot,
        now: Date,
        restoreGraceInterval: TimeInterval = defaultRestoreOutputGraceInterval
    ) -> Date {
        _ = restoreGraceInterval
        var baseline = persistedLastActivityAt
        if snapshot.hasBusyForegroundProcess
            || snapshot.activityState == .working
            || snapshot.activityState == .blocked {
            baseline = max(baseline, now)
        }
        if let restoredAt = snapshot.restoredAt {
            if let inputAt = snapshot.lastUserInputAt,
               inputAt >= restoredAt,
               inputAt <= now {
                baseline = max(baseline, inputAt)
            }
            if let agentAt = snapshot.lastAgentActivityAt,
               agentAt >= restoredAt,
               agentAt <= now {
                baseline = max(baseline, agentAt)
            }
            return baseline
        }

        if let inputAt = snapshot.lastUserInputAt, inputAt <= now {
            baseline = max(baseline, inputAt)
        }
        if let agentAt = snapshot.lastAgentActivityAt, agentAt <= now {
            baseline = max(baseline, agentAt)
        }
        return baseline
    }

    static func evaluate(_ input: FeishuScheduleTabCleanupInput) -> FeishuScheduleTabCleanupDecision {
        guard input.runOutcome.isTabCleanupEligible else {
            return .keep(.ineligibleOutcome)
        }

        guard input.isSchedulerCreatedPane else {
            return .keep(.notSchedulerCreatedPane)
        }

        guard input.paneCountInTab == 1 else {
            return .keep(.tabHasMultiplePanes)
        }

        if input.isAwaitingRestoreStabilization {
            return .keep(.restoring)
        }

        if let state = input.activityState, state == .working || state == .blocked {
            return .keep(.busy(state))
        }

        if input.hasBusyForegroundProcess {
            return .keep(.busyForegroundProcess)
        }

        let effectiveHours = effectiveIdleCloseHours(
            taskOverride: input.taskTabIdleCloseHours,
            globalDefault: input.defaultTabIdleCloseHours
        )
        guard effectiveHours > 0 else {
            return .keep(.disabled)
        }

        let requiredIdleSeconds = effectiveHours * 3600.0
        let idleSeconds = input.now.timeIntervalSince(input.lastActivityAt)
        if idleSeconds >= requiredIdleSeconds {
            return .close
        }
        return .keep(.notIdleLongEnough(remaining: requiredIdleSeconds - idleSeconds))
    }
}
