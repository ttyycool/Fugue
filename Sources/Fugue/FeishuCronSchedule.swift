import Foundation
import FugueControlProtocol

// MARK: - 5-Field Cron Expression Parser & Evaluator

/// Standard 5-field cron expression (`minute hour day-of-month month day-of-week`).
/// Supports `*`, `*/n`, `a`, `a-b`, `a-b/n`, comma-separated lists, month aliases (`JAN`–`DEC`),
/// and weekday aliases (`SUN`–`SAT`, with both `0` and `7` representing Sunday).
struct FeishuCronExpression: Equatable, Sendable {
    enum ParseError: LocalizedError, Equatable, Sendable {
        case invalidFieldCount(Int)
        case invalidField(field: String, token: String)
        case outOfRange(field: String, value: Int, min: Int, max: Int)
        case invalidStep(field: String, token: String)

        var errorDescription: String? {
            switch self {
            case .invalidFieldCount(let count):
                return L(format: "Cron expression must have 5 fields (minute hour day month weekday); found %d.", count)
            case .invalidField(let field, let token):
                return L(format: "Invalid cron %@ field: '%@'.", L(field), token)
            case .outOfRange(let field, let value, let min, let max):
                return L(format: "Cron %@ value %@ is out of range (%@–%@).", L(field), String(value), String(min), String(max))
            case .invalidStep(let field, let token):
                return L(format: "Invalid cron %@ step: '%@'.", L(field), token)
            }
        }
    }

    let rawExpression: String
    let minutes: Set<Int>       // 0...59
    let hours: Set<Int>         // 0...23
    let daysOfMonth: Set<Int>   // 1...31
    let months: Set<Int>        // 1...12
    let daysOfWeek: Set<Int>    // 0...6 (0 = Sunday)
    let isDayOfMonthWildcard: Bool
    let isDayOfWeekWildcard: Bool

    private static let monthAliases: [String: Int] = [
        "JAN": 1, "FEB": 2, "MAR": 3, "APR": 4, "MAY": 5, "JUN": 6,
        "JUL": 7, "AUG": 8, "SEP": 9, "OCT": 10, "NOV": 11, "DEC": 12
    ]

    private static let weekdayAliases: [String: Int] = [
        "SUN": 0, "MON": 1, "TUE": 2, "WED": 3, "THU": 4, "FRI": 5, "SAT": 6
    ]

    init(_ expression: String) throws {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = Self.expandMacro(trimmed)
        let fields = expanded.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard fields.count == 5 else {
            throw ParseError.invalidFieldCount(fields.count)
        }
        self.rawExpression = trimmed
        self.minutes = try Self.parseField(fields[0], name: "minute", min: 0, max: 59)
        self.hours = try Self.parseField(fields[1], name: "hour", min: 0, max: 23)
        self.daysOfMonth = try Self.parseField(fields[2], name: "day-of-month", min: 1, max: 31)
        self.months = try Self.parseField(fields[3], name: "month", min: 1, max: 12, aliases: Self.monthAliases)
        self.daysOfWeek = try Self.parseField(
            fields[4],
            name: "day-of-week",
            min: 0,
            max: 7,
            aliases: Self.weekdayAliases,
            normalizeValue: { $0 == 7 ? 0 : $0 }
        )
        self.isDayOfMonthWildcard = (fields[2] == "*")
        self.isDayOfWeekWildcard = (fields[4] == "*")
    }

    private static func expandMacro(_ expr: String) -> String {
        switch expr.lowercased() {
        case "@yearly", "@annually": return "0 0 1 1 *"
        case "@monthly": return "0 0 1 * *"
        case "@weekly": return "0 0 * * 0"
        case "@daily", "@midnight": return "0 0 * * *"
        case "@hourly": return "0 * * * *"
        default: return expr
        }
    }

    private static func parseField(
        _ raw: String,
        name: String,
        min: Int,
        max: Int,
        aliases: [String: Int] = [:],
        normalizeValue: ((Int) -> Int)? = nil
    ) throws -> Set<Int> {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw ParseError.invalidField(field: name, token: raw) }
        var result = Set<Int>()
        for part in parts {
            guard !part.isEmpty else { throw ParseError.invalidField(field: name, token: raw) }
            let slashParts = part.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard slashParts.count == 1 || slashParts.count == 2 else {
                throw ParseError.invalidStep(field: name, token: part)
            }
            let baseToken = slashParts[0]
            let step: Int
            if slashParts.count == 2 {
                guard let parsedStep = Int(slashParts[1]), parsedStep > 0 else {
                    throw ParseError.invalidStep(field: name, token: part)
                }
                step = parsedStep
            } else {
                step = 1
            }

            let rangeStart: Int
            let rangeEnd: Int
            if baseToken == "*" {
                rangeStart = min
                rangeEnd = (normalizeValue != nil && max == 7) ? 6 : max
            } else if baseToken.contains("-") {
                let bounds = baseToken.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2,
                      let lhs = parseAtom(bounds[0], aliases: aliases),
                      let rhs = parseAtom(bounds[1], aliases: aliases) else {
                    throw ParseError.invalidField(field: name, token: part)
                }
                guard (min...max).contains(lhs) else {
                    throw ParseError.outOfRange(field: name, value: lhs, min: min, max: max)
                }
                guard (min...max).contains(rhs) else {
                    throw ParseError.outOfRange(field: name, value: rhs, min: min, max: max)
                }
                guard lhs <= rhs else {
                    throw ParseError.invalidField(field: name, token: part)
                }
                rangeStart = lhs
                rangeEnd = rhs
            } else {
                guard let single = parseAtom(baseToken, aliases: aliases) else {
                    throw ParseError.invalidField(field: name, token: part)
                }
                guard (min...max).contains(single) else {
                    throw ParseError.outOfRange(field: name, value: single, min: min, max: max)
                }
                rangeStart = single
                rangeEnd = (slashParts.count == 2) ? ((normalizeValue != nil && max == 7) ? 6 : max) : single
            }

            var v = rangeStart
            while v <= rangeEnd {
                result.insert(normalizeValue?(v) ?? v)
                v += step
            }
        }
        guard !result.isEmpty else { throw ParseError.invalidField(field: name, token: raw) }
        return result
    }

    private static func parseAtom(_ token: String, aliases: [String: Int]) -> Int? {
        if let n = Int(token) { return n }
        return aliases[token.uppercased()]
    }

    func matches(_ date: Date, in timeZone: TimeZone) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.month, .day, .weekday, .hour, .minute], from: date)
        guard let month = comps.month,
              let day = comps.day,
              let weekday = comps.weekday,
              let hour = comps.hour,
              let minute = comps.minute else {
            return false
        }
        let dow = weekday - 1 // 0 = Sunday
        guard months.contains(month), hours.contains(hour), minutes.contains(minute) else {
            return false
        }
        return dayMatches(dayOfMonth: day, dayOfWeek: dow)
    }

    private func dayMatches(dayOfMonth: Int, dayOfWeek: Int) -> Bool {
        let domMatch = daysOfMonth.contains(dayOfMonth)
        let dowMatch = daysOfWeek.contains(dayOfWeek)
        if !isDayOfMonthWildcard && !isDayOfWeekWildcard {
            // Classic Vixie cron semantics: union when both DOM and DOW are constrained.
            return domMatch || dowMatch
        }
        return domMatch && dowMatch
    }

    /// Computes the earliest fire instant strictly after `after` (rounded up to the next whole minute).
    func nextFireDate(after: Date, in timeZone: TimeZone, maxYearsAhead: Int = 5) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        // Start at the next whole minute strictly after `after`.
        let truncatedSeconds = floor(after.timeIntervalSince1970 / 60.0) * 60.0
        var candidate = Date(timeIntervalSince1970: truncatedSeconds + 60.0)
        guard let limitDate = cal.date(byAdding: .year, value: maxYearsAhead, to: candidate) else {
            return nil
        }

        let sortedMonths = months.sorted()
        let sortedHours = hours.sorted()
        let sortedMinutes = minutes.sorted()

        var guardSteps = 0
        while candidate <= limitDate && guardSteps < 20_000 {
            guardSteps += 1
            let comps = cal.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: candidate)
            guard let year = comps.year,
                  let month = comps.month,
                  let day = comps.day,
                  let weekday = comps.weekday,
                  let hour = comps.hour,
                  let minute = comps.minute else {
                return nil
            }

            // 1. Month match
            if !months.contains(month) {
                if let nextMonth = sortedMonths.first(where: { $0 > month }),
                   let jumped = cal.date(from: DateComponents(year: year, month: nextMonth, day: 1, hour: 0, minute: 0)) {
                    candidate = jumped
                } else if let firstMonth = sortedMonths.first,
                          let jumped = cal.date(from: DateComponents(year: year + 1, month: firstMonth, day: 1, hour: 0, minute: 0)) {
                    candidate = jumped
                } else {
                    return nil
                }
                continue
            }

            // 2. Day match
            let dow = weekday - 1
            if !dayMatches(dayOfMonth: day, dayOfWeek: dow) {
                let startOfDay = cal.startOfDay(for: candidate)
                guard let nextDay = cal.date(byAdding: .day, value: 1, to: startOfDay) else { return nil }
                candidate = nextDay
                continue
            }

            // 3. Hour match
            if !hours.contains(hour) {
                if let nextHour = sortedHours.first(where: { $0 > hour }),
                   let jumped = cal.date(from: DateComponents(year: year, month: month, day: day, hour: nextHour, minute: sortedMinutes.first ?? 0)) {
                    candidate = jumped
                } else {
                    let startOfDay = cal.startOfDay(for: candidate)
                    guard let nextDay = cal.date(byAdding: .day, value: 1, to: startOfDay) else { return nil }
                    candidate = nextDay
                }
                continue
            }

            // 4. Minute match
            if !minutes.contains(minute) {
                if let nextMinute = sortedMinutes.first(where: { $0 > minute }),
                   let jumped = cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: nextMinute)) {
                    candidate = jumped
                } else {
                    guard let nextHourDate = cal.date(byAdding: .hour, value: 1, to: candidate) else { return nil }
                    let nhComps = cal.dateComponents([.year, .month, .day, .hour], from: nextHourDate)
                    guard let snapped = cal.date(from: DateComponents(
                        year: nhComps.year, month: nhComps.month, day: nhComps.day, hour: nhComps.hour, minute: 0
                    )) else { return nil }
                    candidate = snapped
                }
                continue
            }

            return candidate
        }
        return nil
    }
}

// MARK: - Schedule Trigger Model

enum FeishuScheduleTrigger: Codable, Equatable, Sendable {
    case cron(expression: String, timeZoneID: String? = nil)
    case once(at: Date)
    case interval(minutes: Int)

    var kindLabel: String {
        switch self {
        case .cron: return "cron"
        case .once: return "once"
        case .interval: return "interval"
        }
    }

    var isOnce: Bool {
        if case .once = self { return true }
        return false
    }

    /// Single source of truth for resolving a trigger's runtime time zone:
    /// 1. `.cron` with a valid explicit `timeZoneID` uses that time zone.
    /// 2. Otherwise (`.once`, `.interval`, or legacy `.cron` with `timeZoneID == nil`),
    ///    uses `defaultTimeZoneID` when valid.
    /// 3. Falls back to `systemTimeZone` (defaults to `.current`; injectable in tests).
    func runtimeTimeZone(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> (identifier: String, timeZone: TimeZone) {
        if case .cron(_, let tzID) = self,
           let tzID,
           let valid = FugueScheduleTimeZone.validatedIdentifier(tzID),
           let tz = TimeZone(identifier: valid) {
            return (valid, tz)
        }
        if let defaultTZ = defaultTimeZoneID,
           let valid = FugueScheduleTimeZone.validatedIdentifier(defaultTZ),
           let tz = TimeZone(identifier: valid) {
            return (valid, tz)
        }
        return (systemTimeZone.identifier, systemTimeZone)
    }

    func runtimeTimeZoneIdentifier(
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> String {
        runtimeTimeZone(defaultTimeZoneID: defaultTimeZoneID, systemTimeZone: systemTimeZone).identifier
    }

    /// Time zone used for evaluating cron fire times and rendering schedule title templates.
    /// Uses the cron trigger's explicit `timeZoneID` when valid, otherwise the current system time zone.
    var resolvedTimeZone: TimeZone {
        runtimeTimeZone().timeZone
    }

    var displaySummary: String {
        switch self {
        case .cron(let expr, let tzID):
            if let tzID, !tzID.isEmpty, tzID != TimeZone.current.identifier {
                return "\(expr) (\(tzID))"
            }
            return expr
        case .once(let date):
            return Self.formatLocalTimestamp(date)
        case .interval(let mins):
            return L(format: "Every %d min", mins)
        }
    }

    func validate() throws {
        switch self {
        case .cron(let expr, let tzID):
            _ = try FeishuCronExpression(expr)
            if let tzID, !tzID.isEmpty, FugueScheduleTimeZone.validatedIdentifier(tzID) == nil {
                throw FeishuScheduleEngine.LocalScheduleError.invalidTimeZone(tzID)
            }
        case .once:
            break
        case .interval(let minutes):
            guard (1...10_080).contains(minutes) else {
                throw FeishuCronExpression.ParseError.outOfRange(field: "interval", value: minutes, min: 1, max: 10_080)
            }
        }
    }

    static let minCatchUpGraceSeconds: TimeInterval = 120
    static let maxCatchUpGraceSeconds: TimeInterval = 2 * 60 * 60

    /// Computes the catch-up grace window for a fire time `scheduledAt`.
    /// - `.once`: returns `nil` (one-shot tasks always execute no matter how late).
    /// - `.interval`: half of the interval, clamped to `[120s, 7200s]`.
    /// - `.cron`: half of the interval between `scheduledAt` and the next cron trigger after it, clamped to `[120s, 7200s]`.
    func catchUpGraceWindow(
        from scheduledAt: Date,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> TimeInterval? {
        let period: TimeInterval
        switch self {
        case .once:
            return nil
        case .interval(let minutes):
            period = TimeInterval(max(1, minutes) * 60)
        case .cron:
            if let next = nextRawFireDate(
                after: scheduledAt,
                defaultTimeZoneID: defaultTimeZoneID,
                systemTimeZone: systemTimeZone
            ), next > scheduledAt {
                period = next.timeIntervalSince(scheduledAt)
            } else {
                period = Self.minCatchUpGraceSeconds
            }
        }
        let half = floor(period / 2.0)
        return min(Self.maxCatchUpGraceSeconds, max(Self.minCatchUpGraceSeconds, half))
    }

    func nextRawFireDate(
        after: Date,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> Date? {
        switch self {
        case .cron(let expr, _):
            guard let parsed = try? FeishuCronExpression(expr) else { return nil }
            let tz = runtimeTimeZone(defaultTimeZoneID: defaultTimeZoneID, systemTimeZone: systemTimeZone).timeZone
            return parsed.nextFireDate(after: after, in: tz)
        case .once(let date):
            return date > after ? date : nil
        case .interval(let minutes):
            guard minutes > 0 else { return nil }
            return after.addingTimeInterval(TimeInterval(minutes * 60))
        }
    }

    /// Computes the next eligible fire date after `now`, honoring any bound work calendar.
    /// Skips non-matching calendar days in O(1) day jumps; never infers holidays past coverage.
    /// If the calendar coverage ends before a matching date is found, falls back to the trigger's
    /// next out-of-coverage fire instant (with `calendarOutOfCoverage` check) instead of returning `nil`.
    func nextEligibleRun(
        after now: Date,
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        localFileURL: URL? = FeishuWorkCalendarRegistry.defaultLocalCalendarsURL,
        maxCandidates: Int = 10_000,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> (nextRunAt: Date?, calendarCheck: FeishuCalendarCheck?) {
        nextEligibleRun(
            after: now,
            calendarID: calendarID,
            dayType: dayType,
            localFileURL: localFileURL,
            autoFileURL: FeishuWorkCalendarRegistry.inferredAutoCalendarsURL(for: localFileURL),
            maxCandidates: maxCandidates,
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        )
    }

    func nextEligibleRun(
        after now: Date,
        calendarID: String?,
        dayType: FeishuCalendarDayType,
        localFileURL: URL? = FeishuWorkCalendarRegistry.defaultLocalCalendarsURL,
        autoFileURL: URL?,
        maxCandidates: Int = 10_000,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current
    ) -> (nextRunAt: Date?, calendarCheck: FeishuCalendarCheck?) {
        guard let normalizedCal = FeishuWorkCalendarRegistry.normalizeCalendarID(calendarID) else {
            return (
                nextRawFireDate(
                    after: now,
                    defaultTimeZoneID: defaultTimeZoneID,
                    systemTimeZone: systemTimeZone
                ),
                nil
            )
        }
        if isOnce {
            let check = FeishuWorkCalendarRegistry.checkForTask(
                calendarID: normalizedCal,
                dayType: dayType,
                isOnceTrigger: true,
                at: now,
                localFileURL: localFileURL,
                autoFileURL: autoFileURL
            )
            return (nil, check)
        }
        let calendarDef: FeishuWorkCalendarDefinition
        do {
            calendarDef = try FeishuWorkCalendarRegistry.resolve(
                calendarID: normalizedCal,
                localFileURL: localFileURL,
                autoFileURL: autoFileURL
            )
        } catch {
            let errCheck = FeishuWorkCalendarRegistry.checkForTask(
                calendarID: normalizedCal,
                dayType: dayType,
                isOnceTrigger: false,
                at: now,
                localFileURL: localFileURL,
                autoFileURL: autoFileURL
            )
            return (nil, errCheck)
        }

        let currentCheck = FeishuWorkCalendarRegistry.checkForTask(
            calendarID: normalizedCal,
            dayType: dayType,
            isOnceTrigger: false,
            at: now,
            localFileURL: localFileURL,
            autoFileURL: autoFileURL
        )

        var candidate = nextRawFireDate(
            after: now,
            defaultTimeZoneID: defaultTimeZoneID,
            systemTimeZone: systemTimeZone
        )
        let calTZ = calendarDef.resolvedTimeZone
        var iterations = 0
        while let currentCandidate = candidate, iterations < maxCandidates {
            iterations += 1
            let candidateCheck = FeishuWorkCalendarRegistry.check(
                calendar: calendarDef,
                calendarID: normalizedCal,
                at: currentCandidate
            )
            if candidateCheck.status == .error {
                if let cDate = candidateCheck.date, cDate > calendarDef.coverage.end {
                    var outOfRange = candidateCheck
                    outOfRange.dayType = dayType
                    outOfRange.matches = false
                    // Keep the task alive on its trigger cadence so execution fails visibly
                    // with `calendar_out_of_coverage` and auto-recovers once coverage is updated.
                    return (currentCandidate, outOfRange)
                }
            } else {
                let desired: FeishuCalendarStatus = (dayType == .restday) ? .rest : .working
                if candidateCheck.status == desired {
                    return (currentCandidate, currentCheck)
                }
            }
            guard let midnight = FeishuWorkCalendarRegistry.nextLocalMidnight(after: currentCandidate, in: calTZ) else {
                break
            }
            switch self {
            case .cron:
                candidate = nextRawFireDate(
                    after: midnight.addingTimeInterval(-1),
                    defaultTimeZoneID: defaultTimeZoneID,
                    systemTimeZone: systemTimeZone
                )
            case .interval(let mins):
                let step = TimeInterval(max(1, mins) * 60)
                let delta = midnight.timeIntervalSince(currentCandidate)
                let jumps = max(1, Int(ceil(delta / step)))
                candidate = currentCandidate.addingTimeInterval(TimeInterval(jumps) * step)
            case .once:
                candidate = nil
            }
        }

        var errorCheck = currentCheck ?? FeishuCalendarCheck(
            calendar: normalizedCal,
            status: .error,
            reason: .scheduleExhausted,
            dayType: dayType,
            matches: false
        )
        errorCheck.status = .error
        errorCheck.reason = candidate != nil ? .searchLimit : .scheduleExhausted
        errorCheck.matches = false
        return (nil, errorCheck)
    }

    static func parseOnceDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoWithFrac.date(from: trimmed) { return d }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = .current
            df.dateFormat = fmt
            if let d = df.date(from: trimmed) { return d }
        }
        return nil
    }

    static func formatLocalTimestamp(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df.string(from: date)
    }
}
