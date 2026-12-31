import Foundation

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
