import Foundation
import FugueFoundation

// MARK: - Holiday-CN Upstream Models & Auto-Managed File Schema

struct FeishuWorkCalendarFetchResponse: Equatable, Sendable {
    var statusCode: Int
    var data: Data
}

typealias FeishuWorkCalendarFetcher = @Sendable (_ url: URL) async throws -> FeishuWorkCalendarFetchResponse

struct FeishuHolidayCNDay: Decodable, Equatable, Sendable {
    var name: String?
    var date: String
    var isOffDay: Bool
}

struct FeishuHolidayCNPayload: Decodable, Equatable, Sendable {
    var year: Int
    var papers: [String]?
    var days: [FeishuHolidayCNDay]
}

struct FeishuWorkCalendarAutoSource: Codable, Equatable, Sendable {
    var year: Int
    var url: String
    var papers: [String]
    var fetchedAt: Date

    init(year: Int, url: String, papers: [String] = [], fetchedAt: Date) {
        self.year = year
        self.url = url
        self.papers = papers
        self.fetchedAt = fetchedAt
    }

    private enum CodingKeys: String, CodingKey {
        case year
        case url
        case papers
        case fetchedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.year = try container.decode(Int.self, forKey: .year)
        self.url = try container.decode(String.self, forKey: .url)
        self.papers = (try? container.decodeIfPresent([String].self, forKey: .papers)) ?? []
        self.fetchedAt = (try? container.decodeIfPresent(Date.self, forKey: .fetchedAt)) ?? Date(timeIntervalSince1970: 0)
    }
}

struct FeishuWorkCalendarAutoFile: Codable, Equatable, Sendable {
    var version: Int = 1
    var updatedAt: Date = Date()
    var calendars: [String: FeishuWorkCalendarDefinition]
    var sources: [String: [FeishuWorkCalendarAutoSource]] = [:]

    init(
        version: Int = 1,
        updatedAt: Date = Date(),
        calendars: [String: FeishuWorkCalendarDefinition],
        sources: [String: [FeishuWorkCalendarAutoSource]] = [:]
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.calendars = calendars
        self.sources = sources
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case updatedAt
        case calendars
        case sources
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decode(Int.self, forKey: .version)
        self.updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
        self.calendars = try container.decode([String: FeishuWorkCalendarDefinition].self, forKey: .calendars)
        self.sources = (try? container.decodeIfPresent([String: [FeishuWorkCalendarAutoSource]].self, forKey: .sources)) ?? [:]
    }
}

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

    func jsonObject() -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var dict: [String: Any] = [
            "enabled": enabled,
            "outcome": outcome.rawValue,
            "detail": detail
        ]
        if let lastCheckedAt {
            dict["last_checked_at"] = iso.string(from: lastCheckedAt)
        }
        if let currentCoverageEnd, !currentCoverageEnd.isEmpty {
            dict["coverage_end"] = currentCoverageEnd
        }
        if !updatedYears.isEmpty {
            dict["updated_years"] = updatedYears
        }
        if !pendingYears.isEmpty {
            dict["pending_years"] = pendingYears
        }
        return dict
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

enum FeishuWorkCalendarUpdateValidationError: LocalizedError, Equatable, Sendable {
    case invalidJSON(String)
    case yearMismatch(expected: Int, actual: Int)
    case invalidDate(String)
    case dateOutsideYear(date: String, expectedYear: Int)
    case duplicateDate(String)
    case conflictingDate(String)
    case mergedValidationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidJSON(let reason):
            return L(format: "Invalid holiday-cn JSON: %@", reason)
        case .yearMismatch(let expected, let actual):
            return L(format: "Holiday data year mismatch: expected %@, got %@", String(expected), String(actual))
        case .invalidDate(let date):
            return L(format: "Invalid date in holiday data: %@", date)
        case .dateOutsideYear(let date, let expectedYear):
            return L(format: "Holiday date %@ is outside expected year %@", date, String(expectedYear))
        case .duplicateDate(let date):
            return L(format: "Duplicate date in holiday data: %@", date)
        case .conflictingDate(let date):
            return L(format: "Date appears as both rest day and workday: %@", date)
        case .mergedValidationFailed(let reason):
            return L(format: "Merged calendar failed validation: %@", reason)
        }
    }
}

// MARK: - CN Work Calendar Auto-Updater

@MainActor
final class FeishuWorkCalendarUpdater {
    nonisolated static let defaultPrimaryURLTemplate = "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/{year}.json"
    nonisolated static let defaultFallbackURLTemplate = "https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/{year}.json"
    nonisolated static let checkInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let requestTimeout: TimeInterval = 15

    var primaryURLTemplate: String = defaultPrimaryURLTemplate
    var fallbackURLTemplate: String = defaultFallbackURLTemplate
    var localFileURLProvider: () -> URL?
    var autoFileURLProvider: () -> URL?
    var now: () -> Date
    var isEnabledProvider: () -> Bool
    var fetcher: FeishuWorkCalendarFetcher
    var onStatusChanged: ((FeishuWorkCalendarAutoUpdateStatus) -> Void)?
    var onCalendarUpdated: (() -> Void)?

    private var storedStatus: FeishuWorkCalendarAutoUpdateStatus
    private var isChecking = false

    init(
        localFileURLProvider: @escaping () -> URL? = { FeishuWorkCalendarRegistry.defaultLocalCalendarsURL },
        autoFileURLProvider: @escaping () -> URL? = { FeishuWorkCalendarRegistry.defaultAutoCalendarsURL },
        now: @escaping () -> Date = Date.init,
        isEnabledProvider: @escaping () -> Bool = { FeishuBridgePreferences.defaultScheduleCalendarAutoUpdate },
        fetcher: @escaping FeishuWorkCalendarFetcher = { try await FeishuWorkCalendarUpdater.defaultFetcher($0) },
        initialStatus: FeishuWorkCalendarAutoUpdateStatus? = nil
    ) {
        self.localFileURLProvider = localFileURLProvider
        self.autoFileURLProvider = autoFileURLProvider
        self.now = now
        self.isEnabledProvider = isEnabledProvider
        self.fetcher = fetcher
        self.storedStatus = initialStatus ?? FeishuWorkCalendarAutoUpdateStatus()
    }

    /// Default network fetcher using `URLSession` with system proxy settings and 15-second timeout.
    nonisolated static func defaultFetcher(_ url: URL) async throws -> FeishuWorkCalendarFetchResponse {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = requestTimeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.timeoutInterval = requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return FeishuWorkCalendarFetchResponse(statusCode: statusCode, data: data)
    }

    func currentStatus() -> FeishuWorkCalendarAutoUpdateStatus {
        var snapshot = storedStatus
        snapshot.enabled = isEnabledProvider()
        snapshot.currentCoverageEnd = resolvedChinaCoverageEnd()
        return snapshot
    }

    func loadPersistedStatus(_ status: FeishuWorkCalendarAutoUpdateStatus?) {
        guard let status else { return }
        storedStatus = status
    }

    nonisolated static func url(fromTemplate template: String, year: Int) -> URL? {
        let rendered = template.replacingOccurrences(of: "{year}", with: String(year))
        return URL(string: rendered)
    }

    /// Returns `true` when `date` belongs to `expectedYear` or the cross-year New Year spillover
    /// window (`(expectedYear - 1)-12-25` through `(expectedYear - 1)-12-31`).
    nonisolated static func isAllowedHolidayCNDate(_ date: String, forExpectedYear expectedYear: Int) -> Bool {
        guard FeishuWorkCalendarDefinition.isValidISODate(date) else { return false }
        let yearPrefix = String(format: "%04d-", expectedYear)
        if date.hasPrefix(yearPrefix) {
            return true
        }
        let spilloverStart = String(format: "%04d-12-25", expectedYear - 1)
        let spilloverEnd = String(format: "%04d-12-31", expectedYear - 1)
        return date >= spilloverStart && date <= spilloverEnd
    }

    /// Validates a decoded `holiday-cn` payload for `expectedYear`.
    /// Empty `days` (with matching `year`) returns empty arrays so callers treat it as not yet published.
    nonisolated static func validateHolidayCNPayload(
        _ payload: FeishuHolidayCNPayload,
        expectedYear: Int
    ) throws -> (restDates: [String], workDates: [String]) {
        guard payload.year == expectedYear else {
            throw FeishuWorkCalendarUpdateValidationError.yearMismatch(expected: expectedYear, actual: payload.year)
        }
        if payload.days.isEmpty {
            return ([], [])
        }
        var restSet = Set<String>()
        var workSet = Set<String>()
        for day in payload.days {
            guard FeishuWorkCalendarDefinition.isValidISODate(day.date) else {
                throw FeishuWorkCalendarUpdateValidationError.invalidDate(day.date)
            }
            guard isAllowedHolidayCNDate(day.date, forExpectedYear: expectedYear) else {
                throw FeishuWorkCalendarUpdateValidationError.dateOutsideYear(date: day.date, expectedYear: expectedYear)
            }
            if day.isOffDay {
                if workSet.contains(day.date) {
                    throw FeishuWorkCalendarUpdateValidationError.conflictingDate(day.date)
                }
                guard restSet.insert(day.date).inserted else {
                    throw FeishuWorkCalendarUpdateValidationError.duplicateDate(day.date)
                }
            } else {
                if restSet.contains(day.date) {
                    throw FeishuWorkCalendarUpdateValidationError.conflictingDate(day.date)
                }
                guard workSet.insert(day.date).inserted else {
                    throw FeishuWorkCalendarUpdateValidationError.duplicateDate(day.date)
                }
            }
        }
        return (restSet.sorted(), workSet.sorted())
    }

    /// Merges validated `year` rest/work dates into `base`, extending coverage end to `<year>-12-31`
    /// while leaving `coverage.start` unchanged. Cross-year spillover dates within existing coverage
    /// are merged without introducing duplicates or conflicting entries.
    nonisolated static func merge(
        year: Int,
        restDates: [String],
        workDates: [String],
        into base: FeishuWorkCalendarDefinition
    ) throws -> FeishuWorkCalendarDefinition {
        var merged = base
        let newEnd = String(format: "%04d-12-31", year)
        if newEnd > merged.coverage.end {
            merged.coverage.end = newEnd
        }
        let yearPrefix = String(format: "%04d-", year)
        let incomingDates = Set(restDates).union(workDates)
        let keptRest = merged.restDates.filter { !$0.hasPrefix(yearPrefix) && !incomingDates.contains($0) }
        let keptWork = merged.workDates.filter { !$0.hasPrefix(yearPrefix) && !incomingDates.contains($0) }
        let filteredRest = restDates.filter { $0 >= merged.coverage.start }
        let filteredWork = workDates.filter { $0 >= merged.coverage.start }
        merged.restDates = Array(Set(keptRest).union(filteredRest)).sorted()
        merged.workDates = Array(Set(keptWork).union(filteredWork)).sorted()
        do {
            return try merged.validated()
        } catch {
            throw FeishuWorkCalendarUpdateValidationError.mergedValidationFailed(error.localizedDescription)
        }
    }

    @discardableResult
    func checkForUpdates(at overrideNow: Date? = nil) async -> FeishuWorkCalendarAutoUpdateStatus {
        let checkTime = overrideNow ?? now()
        let enabled = isEnabledProvider()
        let coverageEndBefore = resolvedChinaCoverageEnd()

        guard enabled else {
            let disabledStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: false,
                lastCheckedAt: checkTime,
                outcome: .disabled,
                detail: L("Automatic work calendar updates are disabled."),
                currentCoverageEnd: coverageEndBefore,
                updatedYears: [],
                pendingYears: []
            )
            recordStatus(disabledStatus)
            return disabledStatus
        }

        guard !isChecking else {
            return currentStatus()
        }
        isChecking = true
        defer { isChecking = false }

        let (baseCN, existingSources) = loadManagedBaseChinaCalendar()
        let baseEndYear = FeishuWorkCalendarRegistry.isoYear(of: baseCN.coverage.end) ?? 2027
        let currentYear = FeishuWorkCalendarRegistry.localYear(for: checkTime, in: baseCN.resolvedTimeZone)
        let targetEndYear = currentYear + 1

        if baseEndYear >= targetEndYear {
            let upToDateStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .upToDate,
                detail: L(format: "CN work calendar already covers through %@.", baseCN.coverage.end),
                currentCoverageEnd: resolvedChinaCoverageEnd(),
                updatedYears: [],
                pendingYears: []
            )
            recordStatus(upToDateStatus)
            return upToDateStatus
        }

        var workingCN = baseCN
        var workingSources = existingSources
        var updatedYears: [Int] = []
        var pendingYears: [Int] = []
        var validationErrorDetail: String? = nil
        var networkErrorDetail: String? = nil

        for year in (baseEndYear + 1)...targetEndYear {
            let fetchOutcome = await fetchAndValidateYear(year)
            switch fetchOutcome {
            case .fetched(let restDates, let workDates, let urlString, let papers):
                do {
                    workingCN = try Self.merge(
                        year: year,
                        restDates: restDates,
                        workDates: workDates,
                        into: workingCN
                    )
                    workingSources.removeAll { $0.year == year }
                    workingSources.append(FeishuWorkCalendarAutoSource(
                        year: year,
                        url: urlString,
                        papers: papers,
                        fetchedAt: checkTime
                    ))
                    workingSources.sort { $0.year < $1.year }
                    updatedYears.append(year)
                } catch {
                    validationErrorDetail = "\(year): \(error.localizedDescription)"
                    break
                }
            case .notPublished:
                pendingYears.append(year)
                break
            case .validationFailed(let reason):
                validationErrorDetail = "\(year): \(reason)"
                break
            case .networkFailed(let reason):
                networkErrorDetail = "\(year): \(reason)"
                break
            }
            if validationErrorDetail != nil || networkErrorDetail != nil || !pendingYears.isEmpty {
                // Keep coverage contiguous: do not extend past a missing or rejected year.
                break
            }
        }

        var writeErrorDetail: String? = nil
        if !updatedYears.isEmpty {
            if let autoURL = autoFileURLProvider() {
                do {
                    try writeAutoFile(
                        FeishuWorkCalendarAutoFile(
                            version: 1,
                            updatedAt: checkTime,
                            calendars: [FeishuWorkCalendarRegistry.chinaCalendarID: workingCN],
                            sources: [FeishuWorkCalendarRegistry.chinaCalendarID: workingSources]
                        ),
                        to: autoURL
                    )
                    onCalendarUpdated?()
                } catch {
                    writeErrorDetail = error.localizedDescription
                    updatedYears.removeAll()
                }
            } else {
                writeErrorDetail = L("Managed auto-update calendar path is not configured.")
                updatedYears.removeAll()
            }
        }

        let coverageEndAfter = resolvedChinaCoverageEnd()
        let finalStatus: FeishuWorkCalendarAutoUpdateStatus
        if let writeErrorDetail {
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .failed,
                detail: writeErrorDetail,
                currentCoverageEnd: coverageEndAfter,
                updatedYears: [],
                pendingYears: pendingYears
            )
        } else if !updatedYears.isEmpty {
            let yearsText = updatedYears.map(String.init).joined(separator: ", ")
            var detail = L(format: "Updated CN work calendar for %@ (coverage through %@).", yearsText, workingCN.coverage.end)
            if let validationErrorDetail {
                detail += " " + L(format: "Skipped later year: %@", validationErrorDetail)
            } else if !pendingYears.isEmpty {
                let pendingText = pendingYears.map(String.init).joined(separator: ", ")
                detail += " " + L(format: "Not published yet: %@.", pendingText)
            }
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .updated,
                detail: detail,
                currentCoverageEnd: coverageEndAfter,
                updatedYears: updatedYears,
                pendingYears: pendingYears
            )
        } else if let validationErrorDetail {
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .validationFailed,
                detail: L(format: "Discarded invalid holiday data (%@).", validationErrorDetail),
                currentCoverageEnd: coverageEndAfter,
                updatedYears: [],
                pendingYears: pendingYears
            )
        } else if let networkErrorDetail {
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .failed,
                detail: networkErrorDetail,
                currentCoverageEnd: coverageEndAfter,
                updatedYears: [],
                pendingYears: pendingYears
            )
        } else if !pendingYears.isEmpty {
            let pendingText = pendingYears.map(String.init).joined(separator: ", ")
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .notPublished,
                detail: L(format: "Holiday data for %@ is not published yet.", pendingText),
                currentCoverageEnd: coverageEndAfter,
                updatedYears: [],
                pendingYears: pendingYears
            )
        } else {
            finalStatus = FeishuWorkCalendarAutoUpdateStatus(
                enabled: true,
                lastCheckedAt: checkTime,
                outcome: .upToDate,
                detail: L(format: "CN work calendar already covers through %@.", workingCN.coverage.end),
                currentCoverageEnd: coverageEndAfter,
                updatedYears: [],
                pendingYears: []
            )
        }

        recordStatus(finalStatus)
        return finalStatus
    }

    // MARK: - Private Helpers

    private enum YearFetchResult {
        case fetched(restDates: [String], workDates: [String], url: String, papers: [String])
        case notPublished
        case validationFailed(String)
        case networkFailed(String)
    }

    private func fetchAndValidateYear(_ year: Int) async -> YearFetchResult {
        let templates = [primaryURLTemplate, fallbackURLTemplate]
        var urls: [URL] = []
        for template in templates {
            if let u = Self.url(fromTemplate: template, year: year), !urls.contains(u) {
                urls.append(u)
            }
        }
        guard !urls.isEmpty else {
            return .networkFailed("No valid holiday-cn URL template configured.")
        }

        var lastValidationError: String? = nil
        var lastNetworkError: String? = nil
        var lastStatusWasNotFound = false
        var sawAnyNotFound = false

        for url in urls {
            let response: FeishuWorkCalendarFetchResponse
            do {
                response = try await fetcher(url)
            } catch {
                lastNetworkError = error.localizedDescription
                lastStatusWasNotFound = false
                continue
            }

            if response.statusCode == 404 {
                sawAnyNotFound = true
                lastStatusWasNotFound = true
                continue
            }

            guard (200...299).contains(response.statusCode) else {
                lastNetworkError = "HTTP \(response.statusCode) (\(url.host ?? url.absoluteString))"
                lastStatusWasNotFound = false
                continue
            }

            let payload: FeishuHolidayCNPayload
            do {
                payload = try JSONDecoder().decode(FeishuHolidayCNPayload.self, from: response.data)
            } catch {
                lastValidationError = FeishuWorkCalendarUpdateValidationError.invalidJSON(error.localizedDescription).localizedDescription
                lastStatusWasNotFound = false
                continue
            }

            do {
                let (restDates, workDates) = try Self.validateHolidayCNPayload(payload, expectedYear: year)
                if restDates.isEmpty && workDates.isEmpty {
                    return .notPublished
                }
                return .fetched(
                    restDates: restDates,
                    workDates: workDates,
                    url: url.absoluteString,
                    papers: payload.papers ?? []
                )
            } catch {
                lastValidationError = error.localizedDescription
                lastStatusWasNotFound = false
                continue
            }
        }

        if let lastValidationError {
            return .validationFailed(lastValidationError)
        }
        if lastStatusWasNotFound || (sawAnyNotFound && lastNetworkError == nil) {
            return .notPublished
        }
        return .networkFailed(lastNetworkError ?? "Failed to fetch holiday data.")
    }

    private func loadManagedBaseChinaCalendar() -> (FeishuWorkCalendarDefinition, [FeishuWorkCalendarAutoSource]) {
        let builtin = FeishuWorkCalendarRegistry.builtinChina
        guard let autoURL = autoFileURLProvider(),
              FileManager.default.fileExists(atPath: autoURL.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: autoURL.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue <= FeishuWorkCalendarRegistry.maxLocalFileBytes,
              let data = try? Data(contentsOf: autoURL) else {
            return (builtin, [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let autoFile = try? decoder.decode(FeishuWorkCalendarAutoFile.self, from: data),
           autoFile.version == 1,
           let managedCN = autoFile.calendars[FeishuWorkCalendarRegistry.chinaCalendarID],
           let validCN = try? managedCN.validated(),
           validCN.coverage.end >= builtin.coverage.end {
            let sources = autoFile.sources[FeishuWorkCalendarRegistry.chinaCalendarID] ?? []
            return (validCN, sources)
        }
        // Fallback: if the managed file lacks our full schema but has a valid calendars.cn entry.
        if let validCN = FeishuWorkCalendarRegistry.loadValidManagedCalendar(
            calendarID: FeishuWorkCalendarRegistry.chinaCalendarID,
            autoFileURL: autoURL
        ), validCN.coverage.end >= builtin.coverage.end {
            return (validCN, [])
        }
        return (builtin, [])
    }

    private func writeAutoFile(_ file: FeishuWorkCalendarAutoFile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    private func resolvedChinaCoverageEnd() -> String? {
        if let resolved = try? FeishuWorkCalendarRegistry.resolve(
            calendarID: FeishuWorkCalendarRegistry.chinaCalendarID,
            localFileURL: localFileURLProvider(),
            autoFileURL: autoFileURLProvider()
        ) {
            return resolved.coverage.end
        }
        return FeishuWorkCalendarRegistry.builtinChina.coverage.end
    }

    private func recordStatus(_ status: FeishuWorkCalendarAutoUpdateStatus) {
        storedStatus = status
        onStatusChanged?(status)
    }
}
