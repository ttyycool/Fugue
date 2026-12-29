import Foundation
import FugueControlProtocol
import FugueFoundation

// MARK: - Feishu Work Calendar Models

enum FeishuCalendarDayType: String, CaseIterable, Codable, Identifiable, Sendable {
    case workday
    case restday

    var id: String { rawValue }

    var label: String {
        switch self {
        case .workday: return L("Workday")
        case .restday: return L("Rest day")
        }
    }
}

enum FeishuCalendarStatus: String, Codable, Equatable, Sendable {
    case working
    case rest
    case error
    case bypassed
}

enum FeishuCalendarReason: String, Codable, Equatable, Sendable {
    case workDate = "work_date"
    case restDate = "rest_date"
    case workWeek = "work_week"
    case restWeek = "rest_week"
    case calendarMissing = "calendar_missing"
    case calendarInvalid = "calendar_invalid"
    case calendarOutOfCoverage = "calendar_out_of_coverage"
    case manualBypass = "manual_bypass"
    case calendarOnceUnsupported = "calendar_once_unsupported"
    case searchLimit = "search_limit"
    case scheduleExhausted = "schedule_exhausted"
}

struct FeishuWorkCalendarDisplayNames: Codable, Equatable, Sendable {
    var zh: String?
    var en: String?

    var localized: String {
        if Localization.shared.language.resolved == .simplifiedChinese {
            return zh ?? en ?? ""
        }
        return en ?? zh ?? ""
    }
}

struct FeishuWorkCalendarCoverage: Codable, Equatable, Sendable {
    var start: String
    var end: String
}

struct FeishuWorkCalendarDefinition: Codable, Equatable, Sendable {
    var displayNames: FeishuWorkCalendarDisplayNames?
    var timeZone: String
    var coverage: FeishuWorkCalendarCoverage
    /// 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
    var workWeek: [Int]
    var restDates: [String]
    var workDates: [String]

    enum ValidationError: LocalizedError, Equatable, Sendable {
        case invalidTimeZone(String)
        case invalidDate(String)
        case invalidCoverage(String, String)
        case invalidWeekday(Int)
        case duplicateEntries(String)
        case conflictingDates(String)
        case dateOutsideCoverage(String)

        var errorDescription: String? {
            switch self {
            case .invalidTimeZone(let tz): return L(format: "Invalid calendar time zone: %@", tz)
            case .invalidDate(let date): return L(format: "Invalid calendar date: %@", date)
            case .invalidCoverage(let start, let end): return L(format: "Invalid calendar coverage: %@ > %@", start, end)
            case .invalidWeekday(let day): return L(format: "Invalid weekday index: %d", day)
            case .duplicateEntries(let field): return L(format: "Duplicate entries in calendar %@", field)
            case .conflictingDates(let date): return L(format: "Date appears in both restDates and workDates: %@", date)
            case .dateOutsideCoverage(let date): return L(format: "Date is outside calendar coverage: %@", date)
            }
        }
    }

    func validated() throws -> FeishuWorkCalendarDefinition {
        guard !timeZone.isEmpty, timeZone != "Etc/Unknown", TimeZone(identifier: timeZone) != nil else {
            throw ValidationError.invalidTimeZone(timeZone)
        }
        guard Self.isValidISODate(coverage.start) else {
            throw ValidationError.invalidDate(coverage.start)
        }
        guard Self.isValidISODate(coverage.end) else {
            throw ValidationError.invalidDate(coverage.end)
        }
        guard coverage.start <= coverage.end else {
            throw ValidationError.invalidCoverage(coverage.start, coverage.end)
        }
        var seenWeek = Set<Int>()
        for day in workWeek {
            guard (0...6).contains(day) else { throw ValidationError.invalidWeekday(day) }
            guard seenWeek.insert(day).inserted else { throw ValidationError.duplicateEntries("workWeek") }
        }
        var restSet = Set<String>()
        for date in restDates {
            guard Self.isValidISODate(date) else { throw ValidationError.invalidDate(date) }
            guard date >= coverage.start && date <= coverage.end else { throw ValidationError.dateOutsideCoverage(date) }
            guard restSet.insert(date).inserted else { throw ValidationError.duplicateEntries("restDates") }
        }
        var workSet = Set<String>()
        for date in workDates {
            guard Self.isValidISODate(date) else { throw ValidationError.invalidDate(date) }
            guard date >= coverage.start && date <= coverage.end else { throw ValidationError.dateOutsideCoverage(date) }
            guard workSet.insert(date).inserted else { throw ValidationError.duplicateEntries("workDates") }
            if restSet.contains(date) {
                throw ValidationError.conflictingDates(date)
            }
        }
        return self
    }

    static func isValidISODate(_ value: String) -> Bool {
        guard value.count == 10 else { return false }
        let bytes = Array(value.utf8)
        guard bytes[4] == 45 && bytes[7] == 45 else { return false } // '-'
        guard let y = Int(value.prefix(4)),
              let m = Int(value.dropFirst(5).prefix(2)),
              let d = Int(value.dropFirst(8).prefix(2)),
              (1...12).contains(m), (1...31).contains(d) else {
            return false
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        guard let date = cal.date(from: comps) else { return false }
        let roundTrip = cal.dateComponents([.year, .month, .day], from: date)
        return roundTrip.year == y && roundTrip.month == m && roundTrip.day == d
    }

    var resolvedTimeZone: TimeZone {
        TimeZone(identifier: timeZone) ?? TimeZone(secondsFromGMT: 8 * 3600)!
    }
}

struct FeishuCalendarCheck: Codable, Equatable, Sendable {
    var calendar: String
    var status: FeishuCalendarStatus
    var reason: FeishuCalendarReason
    var date: String? = nil
    var timeZone: String? = nil
    var displayNames: FeishuWorkCalendarDisplayNames? = nil
    var dayType: FeishuCalendarDayType? = nil
    var matches: Bool? = nil

    var localizedSummary: String {
        let name = displayNames?.localized.isEmpty == false ? displayNames!.localized : calendar
        switch status {
        case .working:
            return L(format: "%@: Workday (%@)", name, date ?? "")
        case .rest:
            return L(format: "%@: Rest day (%@)", name, date ?? "")
        case .bypassed:
            return L(format: "%@: Manual run (calendar bypassed)", name)
        case .error:
            return L(format: "%@: Calendar error (%@)", name, reason.rawValue)
        }
    }
}

struct FeishuWorkCalendarSummary: Equatable, Identifiable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case builtin
        case autoUpdated = "auto_updated"
        case local

        var localizedLabel: String {
            switch self {
            case .builtin: return L("Built-in")
            case .autoUpdated: return L("Auto-updated")
            case .local: return L("Custom")
            }
        }

        var cliSourceLabel: String {
            switch self {
            case .builtin: return "builtin"
            case .autoUpdated: return "auto_updated"
            case .local: return "custom"
            }
        }
    }

    var id: String
    var kind: Kind
    var displayNames: FeishuWorkCalendarDisplayNames?
    var timeZone: String?
    var coverage: FeishuWorkCalendarCoverage?
    var error: String?

    var displayLabel: String {
        let title = displayNames?.localized ?? ""
        return title.isEmpty ? id : "\(title) (\(id))"
    }
}

struct FeishuWorkCalendarResolution: Equatable, Sendable {
    var definition: FeishuWorkCalendarDefinition
    var source: FeishuWorkCalendarSummary.Kind
}

// MARK: - Work Calendar Registry (Built-in CN Statutory Work Calendar + Auto-Updated + Local Extensions)

enum FeishuWorkCalendarRegistry {
    static let chinaCalendarID = "cn"
    static let maxLocalFileBytes = 1024 * 1024

    /// Official China Statutory Work Calendar for 2026–2027:
    /// - 2026: 国务院办公厅《关于2026年部分节假日安排的通知》（`国办发明电〔2025〕7号`，2025-11-04 发布）
    ///   (33 restDates, 6 workDates)
    /// - 2027: 国务院办公厅《关于2027年部分节假日安排的通知》（`国办发明电〔2026〕10号`，2026-11-05 发布）
    ///   (29 restDates, 5 workDates)
    static let builtinChina = FeishuWorkCalendarDefinition(
        displayNames: FeishuWorkCalendarDisplayNames(
            zh: "中国法定工作日历",
            en: "China Statutory Work Calendar"
        ),
        timeZone: "Asia/Shanghai",
        coverage: FeishuWorkCalendarCoverage(start: "2026-01-01", end: "2027-12-31"),
        workWeek: [1, 2, 3, 4, 5],
        restDates: [
            // 2026
            "2026-01-01", "2026-01-02", "2026-01-03",
            "2026-02-15", "2026-02-16", "2026-02-17", "2026-02-18", "2026-02-19",
            "2026-02-20", "2026-02-21", "2026-02-22", "2026-02-23",
            "2026-04-04", "2026-04-05", "2026-04-06",
            "2026-05-01", "2026-05-02", "2026-05-03", "2026-05-04", "2026-05-05",
            "2026-06-19", "2026-06-20", "2026-06-21",
            "2026-09-25", "2026-09-26", "2026-09-27",
            "2026-10-01", "2026-10-02", "2026-10-03", "2026-10-04",
            "2026-10-05", "2026-10-06", "2026-10-07",
            // 2027
            "2027-01-01", "2027-01-02", "2027-01-03",
            "2027-02-05", "2027-02-06", "2027-02-07", "2027-02-08", "2027-02-09",
            "2027-02-10", "2027-02-11", "2027-02-12", "2027-02-13",
            "2027-04-03", "2027-04-04", "2027-04-05",
            "2027-05-01", "2027-05-02", "2027-05-03", "2027-05-04", "2027-05-05",
            "2027-06-09", "2027-09-15",
            "2027-10-01", "2027-10-02", "2027-10-03", "2027-10-04",
            "2027-10-05", "2027-10-06", "2027-10-07"
        ],
        workDates: [
            // 2026
            "2026-01-04", "2026-02-14", "2026-02-28",
            "2026-05-09", "2026-09-20", "2026-10-10",
            // 2027
            "2027-01-31", "2027-02-14", "2027-05-08",
            "2027-09-26", "2027-10-09"
        ]
    )

    static let builtinCalendars: [String: FeishuWorkCalendarDefinition] = [
        chinaCalendarID: builtinChina
    ]

    static var defaultLocalCalendarsURL: URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/feishu-work-calendars.json")
    }

    static var defaultAutoCalendarsURL: URL {
        FugueStateDirectory.effectiveHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/Fugue/feishu-work-calendars.auto.json")
    }

    /// Infers `defaultAutoCalendarsURL` only when the caller passed the standard local calendars URL,
    /// preserving full disk isolation for tests passing `nil` or a temporary file URL.
    static func inferredAutoCalendarsURL(for localFileURL: URL?) -> URL? {
        guard let localFileURL else { return nil }
        if localFileURL.standardizedFileURL == defaultLocalCalendarsURL.standardizedFileURL {
            return defaultAutoCalendarsURL
        }
        return nil
    }

    static func normalizeCalendarID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "none" else {
            return nil
        }
        guard isValidCalendarName(trimmed) else { return nil }
        return trimmed
    }

    static func isValidCalendarName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64, name.lowercased() != "none" else { return false }
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first,
              CharacterSet.alphanumerics.contains(first) else {
            return false
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "_-")
        return scalars.allSatisfy { allowed.contains($0) }
    }

    enum ResolveError: Error, Equatable {
        case missing
        case invalid
    }

    private static func sourcePriority(_ kind: FeishuWorkCalendarSummary.Kind) -> Int {
        switch kind {
        case .local: return 3
        case .autoUpdated: return 2
        case .builtin: return 1
        }
    }

    static func resolveDetailed(
        calendarID: String,
        localFileURL: URL? = defaultLocalCalendarsURL,
        autoFileURL: URL?
    ) throws -> FeishuWorkCalendarResolution {
        guard isValidCalendarName(calendarID) else {
            throw ResolveError.invalid
        }

        var candidates: [FeishuWorkCalendarResolution] = []
        var localHadInvalidEntry = false

        // Candidate 1: User custom file (`feishu-work-calendars.json`).
        do {
            let localMap = try loadLocalCalendarsMap(from: localFileURL)
            if let local = localMap[calendarID] {
                if let validLocal = try? local.validated() {
                    candidates.append(FeishuWorkCalendarResolution(definition: validLocal, source: .local))
                } else {
                    localHadInvalidEntry = true
                }
            } else if let rawLocal = loadRawLocalCalendarObjects(from: localFileURL),
                      rawLocal[calendarID] != nil {
                localHadInvalidEntry = true
            }
        } catch ResolveError.missing {
            // Absent custom file is normal.
        } catch {
            localHadInvalidEntry = true
        }

        // Candidate 2: Managed auto-updated file (`feishu-work-calendars.auto.json`).
        // Any corruption or validation failure in the managed file is silently ignored.
        if let autoDef = loadValidManagedCalendar(calendarID: calendarID, autoFileURL: autoFileURL) {
            candidates.append(FeishuWorkCalendarResolution(definition: autoDef, source: .autoUpdated))
        }

        // Candidate 3: Built-in calendar definition.
        if let builtin = builtinCalendars[calendarID],
           let validBuiltin = try? builtin.validated() {
            candidates.append(FeishuWorkCalendarResolution(definition: validBuiltin, source: .builtin))
        }

        // Choose the valid candidate with the latest coverage end date;
        // break ties by User custom > Auto-updated > Built-in.
        if let winner = candidates.max(by: { lhs, rhs in
            if lhs.definition.coverage.end != rhs.definition.coverage.end {
                return lhs.definition.coverage.end < rhs.definition.coverage.end
            }
            return sourcePriority(lhs.source) < sourcePriority(rhs.source)
        }) {
            return winner
        }

        if localHadInvalidEntry {
            throw ResolveError.invalid
        }
        throw ResolveError.missing
    }

    static func resolve(
        calendarID: String,
        localFileURL: URL? = defaultLocalCalendarsURL
    ) throws -> FeishuWorkCalendarDefinition {
        try resolve(
            calendarID: calendarID,
            localFileURL: localFileURL,
            autoFileURL: inferredAutoCalendarsURL(for: localFileURL)
        )
    }

    static func resolve(
        calendarID: String,
        localFileURL: URL? = defaultLocalCalendarsURL,
        autoFileURL: URL?
    ) throws -> FeishuWorkCalendarDefinition {
        try resolveDetailed(
            calendarID: calendarID,
            localFileURL: localFileURL,
            autoFileURL: autoFileURL
        ).definition
    }

    /// Loads a single validated definition from the managed auto-update file, returning `nil` if
    /// missing, unreadable, malformed, or invalid.
    static func loadValidManagedCalendar(
        calendarID: String,
        autoFileURL: URL?
    ) -> FeishuWorkCalendarDefinition? {
        guard let autoMap = try? loadLocalCalendarsMap(from: autoFileURL),
              let def = autoMap[calendarID],
              let valid = try? def.validated() else {
            return nil
        }
        return valid
    }

    static func listCalendars(localFileURL: URL? = defaultLocalCalendarsURL) -> [FeishuWorkCalendarSummary] {
        listCalendars(
            localFileURL: localFileURL,
            autoFileURL: inferredAutoCalendarsURL(for: localFileURL)
        )
    }

    static func listCalendars(
        localFileURL: URL? = defaultLocalCalendarsURL,
        autoFileURL: URL?
    ) -> [FeishuWorkCalendarSummary] {
        var result: [FeishuWorkCalendarSummary] = []
        var listedIDs = Set<String>()

        for id in builtinCalendars.keys.sorted() {
            let resolved = (try? resolveDetailed(calendarID: id, localFileURL: localFileURL, autoFileURL: autoFileURL))
                ?? FeishuWorkCalendarResolution(definition: builtinCalendars[id]!, source: .builtin)
            result.append(FeishuWorkCalendarSummary(
                id: id,
                kind: resolved.source,
                displayNames: resolved.definition.displayNames,
                timeZone: resolved.definition.timeZone,
                coverage: resolved.definition.coverage,
                error: nil
            ))
            listedIDs.insert(id)
        }

        if let rawEntries = loadRawLocalCalendarObjects(from: localFileURL) {
            for id in rawEntries.keys.sorted() where !listedIDs.contains(id) {
                listedIDs.insert(id)
                guard isValidCalendarName(id) else {
                    result.append(FeishuWorkCalendarSummary(id: id, kind: .local, displayNames: nil, timeZone: nil, coverage: nil, error: FeishuCalendarReason.calendarInvalid.rawValue))
                    continue
                }
                if let resolved = try? resolveDetailed(calendarID: id, localFileURL: localFileURL, autoFileURL: autoFileURL) {
                    result.append(FeishuWorkCalendarSummary(
                        id: id,
                        kind: resolved.source,
                        displayNames: resolved.definition.displayNames,
                        timeZone: resolved.definition.timeZone,
                        coverage: resolved.definition.coverage,
                        error: nil
                    ))
                } else {
                    result.append(FeishuWorkCalendarSummary(id: id, kind: .local, displayNames: nil, timeZone: nil, coverage: nil, error: FeishuCalendarReason.calendarInvalid.rawValue))
                }
            }
        }

        if let autoMap = try? loadLocalCalendarsMap(from: autoFileURL) {
            for id in autoMap.keys.sorted() where !listedIDs.contains(id) {
                guard isValidCalendarName(id),
                      let valid = try? autoMap[id]?.validated() else {
                    continue
                }
                listedIDs.insert(id)
                result.append(FeishuWorkCalendarSummary(
                    id: id,
                    kind: .autoUpdated,
                    displayNames: valid.displayNames,
                    timeZone: valid.timeZone,
                    coverage: valid.coverage,
                    error: nil
                ))
            }
        }

        return result
    }

    static func check(
        calendar: FeishuWorkCalendarDefinition,
        calendarID: String,
        at instant: Date
    ) -> FeishuCalendarCheck {
        let tz = calendar.resolvedTimeZone
        let dateStr = localDateString(for: instant, in: tz)
        if dateStr < calendar.coverage.start || dateStr > calendar.coverage.end {
            return FeishuCalendarCheck(
                calendar: calendarID,
                status: .error,
                reason: .calendarOutOfCoverage,
                date: dateStr,
                timeZone: calendar.timeZone,
                displayNames: calendar.displayNames
            )
        }
        if calendar.workDates.contains(dateStr) {
            return FeishuCalendarCheck(
                calendar: calendarID,
                status: .working,
                reason: .workDate,
                date: dateStr,
                timeZone: calendar.timeZone,
                displayNames: calendar.displayNames
            )
        }
        if calendar.restDates.contains(dateStr) {
            return FeishuCalendarCheck(
                calendar: calendarID,
                status: .rest,
                reason: .restDate,
                date: dateStr,
                timeZone: calendar.timeZone,
                displayNames: calendar.displayNames
            )
        }
        let weekday0 = localWeekdayZeroBasedSunday(for: instant, in: tz)
        let isWorking = calendar.workWeek.contains(weekday0)
        return FeishuCalendarCheck(
            calendar: calendarID,
            status: isWorking ? .working : .rest,
            reason: isWorking ? .workWeek : .restWeek,
            date: dateStr,
            timeZone: calendar.timeZone,
            displayNames: calendar.displayNames
        )
    }

    static func checkForTask(
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        isOnceTrigger: Bool,
        at instant: Date,
        localFileURL: URL? = defaultLocalCalendarsURL
    ) -> FeishuCalendarCheck? {
        checkForTask(
            calendarID: calendarID,
            dayType: dayType,
            isOnceTrigger: isOnceTrigger,
            at: instant,
            localFileURL: localFileURL,
            autoFileURL: inferredAutoCalendarsURL(for: localFileURL)
        )
    }

    static func checkForTask(
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        isOnceTrigger: Bool,
        at instant: Date,
        localFileURL: URL? = defaultLocalCalendarsURL,
        autoFileURL: URL?
    ) -> FeishuCalendarCheck? {
        guard let rawID = calendarID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty else {
            return nil
        }
        if isOnceTrigger {
            return FeishuCalendarCheck(
                calendar: rawID,
                status: .error,
                reason: .calendarOnceUnsupported,
                displayNames: builtinCalendars[rawID]?.displayNames,
                dayType: dayType,
                matches: false
            )
        }
        do {
            let def = try resolve(calendarID: rawID, localFileURL: localFileURL, autoFileURL: autoFileURL)
            var result = check(calendar: def, calendarID: rawID, at: instant)
            result.dayType = dayType
            if result.status == .error {
                result.matches = false
            } else {
                let desired: FeishuCalendarStatus = (dayType == .restday) ? .rest : .working
                result.matches = (result.status == desired)
            }
            return result
        } catch ResolveError.missing {
            return FeishuCalendarCheck(
                calendar: rawID,
                status: .error,
                reason: .calendarMissing,
                dayType: dayType,
                matches: false
            )
        } catch {
            return FeishuCalendarCheck(
                calendar: isValidCalendarName(rawID) ? rawID : "(invalid)",
                status: .error,
                reason: .calendarInvalid,
                displayNames: builtinCalendars[rawID]?.displayNames,
                dayType: dayType,
                matches: false
            )
        }
    }

    static func manualBypassCheck(
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        localFileURL: URL? = defaultLocalCalendarsURL
    ) -> FeishuCalendarCheck? {
        manualBypassCheck(
            calendarID: calendarID,
            dayType: dayType,
            localFileURL: localFileURL,
            autoFileURL: inferredAutoCalendarsURL(for: localFileURL)
        )
    }

    static func manualBypassCheck(
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        localFileURL: URL? = defaultLocalCalendarsURL,
        autoFileURL: URL?
    ) -> FeishuCalendarCheck? {
        guard let rawID = calendarID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty else {
            return nil
        }
        let names = (try? resolve(calendarID: rawID, localFileURL: localFileURL, autoFileURL: autoFileURL))?.displayNames
            ?? builtinCalendars[rawID]?.displayNames
        return FeishuCalendarCheck(
            calendar: rawID,
            status: .bypassed,
            reason: .manualBypass,
            displayNames: names,
            dayType: dayType,
            matches: true
        )
    }

    // MARK: - Date Helpers

    static func localDateString(for date: Date, in timeZone: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func localYear(for date: Date, in timeZone: TimeZone) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.component(.year, from: date)
    }

    static func isoYear(of isoDate: String) -> Int? {
        guard FeishuWorkCalendarDefinition.isValidISODate(isoDate) else { return nil }
        return Int(isoDate.prefix(4))
    }

    static func daysUntilCoverageEnd(for calendar: FeishuWorkCalendarDefinition, at instant: Date) -> Int? {
        let todayStr = localDateString(for: instant, in: calendar.resolvedTimeZone)
        return daysBetweenISODates(from: todayStr, to: calendar.coverage.end)
    }

    static func daysBetweenISODates(from startDate: String, to endDate: String) -> Int? {
        guard let start = utcMidnightDate(fromISODate: startDate),
              let end = utcMidnightDate(fromISODate: endDate) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal.dateComponents([.day], from: start, to: end).day
    }

    private static func utcMidnightDate(fromISODate value: String) -> Date? {
        guard FeishuWorkCalendarDefinition.isValidISODate(value),
              let y = Int(value.prefix(4)),
              let m = Int(value.dropFirst(5).prefix(2)),
              let d = Int(value.dropFirst(8).prefix(2)) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal.date(from: DateComponents(year: y, month: m, day: d))
    }

    /// 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
    static func localWeekdayZeroBasedSunday(for date: Date, in timeZone: TimeZone) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        // Foundation weekday is 1 = Sunday ... 7 = Saturday.
        let wd = cal.component(.weekday, from: date)
        return max(0, min(6, wd - 1))
    }

    static func nextLocalMidnight(after date: Date, in timeZone: TimeZone) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let startOfDay = cal.startOfDay(for: date)
        return cal.date(byAdding: .day, value: 1, to: startOfDay)
    }

    // MARK: - Local JSON Loading

    private static func loadRawLocalCalendarObjects(from url: URL?) -> [String: Any]? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue <= maxLocalFileBytes,
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["version"] as? Int) == 1,
              let calendars = root["calendars"] as? [String: Any] else {
            return nil
        }
        return calendars
    }

    private static func loadLocalCalendarsMap(from url: URL?) throws -> [String: FeishuWorkCalendarDefinition] {
        guard let url else { throw ResolveError.missing }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ResolveError.missing
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue <= maxLocalFileBytes else {
            throw ResolveError.invalid
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ResolveError.invalid
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["version"] as? Int) == 1,
              let calendars = root["calendars"] as? [String: Any] else {
            throw ResolveError.invalid
        }
        var parsed: [String: FeishuWorkCalendarDefinition] = [:]
        for (key, value) in calendars {
            guard let itemData = try? JSONSerialization.data(withJSONObject: value),
                  let def = try? JSONDecoder().decode(FeishuWorkCalendarDefinition.self, from: itemData) else {
                continue
            }
            parsed[key] = def
        }
        return parsed
    }
}
