import Foundation

struct FeishuWorkCalendarAutoUpdateStatus: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Equatable, Sendable {
        case neverChecked = "never_checked"
        case updated
        case upToDate = "up_to_date"
        case notPublished = "not_published"
        case disabled
        case validationFailed = "validation_failed"
        case failed

        var isError: Bool {
            self == .failed || self == .validationFailed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self)) ?? ""
            self = Outcome(rawValue: raw) ?? .neverChecked
        }
    }

    var enabled: Bool = FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate
    var lastCheckedAt: Date? = nil
    var outcome: Outcome = .neverChecked
    var detail: String = ""
    var currentCoverageEnd: String? = nil
    var updatedYears: [Int] = []
    var pendingYears: [Int] = []

    init(
        enabled: Bool = FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate,
        lastCheckedAt: Date? = nil,
        outcome: Outcome = .neverChecked,
        detail: String = "",
        currentCoverageEnd: String? = nil,
        updatedYears: [Int] = [],
        pendingYears: [Int] = []
    ) {
        self.enabled = enabled
        self.lastCheckedAt = lastCheckedAt
        self.outcome = outcome
        self.detail = detail
        self.currentCoverageEnd = currentCoverageEnd
        self.updatedYears = updatedYears
        self.pendingYears = pendingYears
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case lastCheckedAt
        case outcome
        case detail
        case currentCoverageEnd
        case updatedYears
        case pendingYears
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate
        self.lastCheckedAt = try? container.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        self.outcome = (try? container.decodeIfPresent(Outcome.self, forKey: .outcome)) ?? .neverChecked
        self.detail = (try? container.decodeIfPresent(String.self, forKey: .detail)) ?? ""
        self.currentCoverageEnd = try? container.decodeIfPresent(String.self, forKey: .currentCoverageEnd)
        self.updatedYears = (try? container.decodeIfPresent([Int].self, forKey: .updatedYears)) ?? []
        self.pendingYears = (try? container.decodeIfPresent([Int].self, forKey: .pendingYears)) ?? []
    }
}

/// Persisted state for work-calendar auto-update checks and expiry reminder throttling.
struct FeishuWorkCalendarState: Codable, Equatable, Sendable {
    var lastAutoUpdateStatus: FeishuWorkCalendarAutoUpdateStatus? = nil
    var lastExpiryReminderAtByCalendar: [String: Date] = [:]
    var lastExpiryReminderCoverageEndByCalendar: [String: String] = [:]

    static let empty = FeishuWorkCalendarState()

    init(
        lastAutoUpdateStatus: FeishuWorkCalendarAutoUpdateStatus? = nil,
        lastExpiryReminderAtByCalendar: [String: Date] = [:],
        lastExpiryReminderCoverageEndByCalendar: [String: String] = [:]
    ) {
        self.lastAutoUpdateStatus = lastAutoUpdateStatus
        self.lastExpiryReminderAtByCalendar = lastExpiryReminderAtByCalendar
        self.lastExpiryReminderCoverageEndByCalendar = lastExpiryReminderCoverageEndByCalendar
    }

    private enum CodingKeys: String, CodingKey {
        case lastAutoUpdateStatus
        case lastExpiryReminderAtByCalendar
        case lastExpiryReminderCoverageEndByCalendar
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.lastAutoUpdateStatus = try? container.decodeIfPresent(FeishuWorkCalendarAutoUpdateStatus.self, forKey: .lastAutoUpdateStatus)
        self.lastExpiryReminderAtByCalendar = (try? container.decodeIfPresent([String: Date].self, forKey: .lastExpiryReminderAtByCalendar)) ?? [:]
        self.lastExpiryReminderCoverageEndByCalendar = (try? container.decodeIfPresent([String: String].self, forKey: .lastExpiryReminderCoverageEndByCalendar)) ?? [:]
    }
}
