import Foundation

/// The checks the Terminal's schedule editor and Schedule Defaults make before they save, with
/// its messages, so a mistake is named here as it is there instead of going to the server first:
/// the time zone (`FugueScheduleTimeZone`), the cron expression (`FeishuCronExpression`), the
/// title template (`FeishuScheduleTitleTemplate`), the workspace name
/// (`FugueScheduleWorkspaceName`) and a group's chat id (`FeishuScheduleTarget`). Each only says
/// whether the text is well formed; the server still decides what a task does.
/// `ServerSettingsDriftTests` (FugueTests) compares every one with the Terminal's.
enum ScheduleValidation {
    // MARK: Time zone

    private static let knownTimeZones = Set(TimeZone.knownTimeZoneIdentifiers)
    private static let extraTimeZones: Set<String> = ["UTC", "GMT", "Etc/UTC", "Etc/GMT"]

    /// `raw` as an IANA time zone that reads the same in Foundation and in POSIX `TZ`, or nil:
    /// offset forms (`GMT+8`) and abbreviations absent from zoneinfo (`PST`) are refused.
    static func timeZone(_ raw: String) -> String? {
        guard !raw.contains(where: \.isNewline) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "Etc/Unknown" else { return nil }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("."), !trimmed.contains("..") else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ scalar in
            scalar.isASCII && ((scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) || scalar == "/" || scalar == "_" || scalar == "-" || scalar == "+")
        }) else { return nil }
        guard TimeZone(identifier: trimmed) != nil else { return nil }
        if knownTimeZones.contains(trimmed) || extraTimeZones.contains(trimmed) { return trimmed }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: "/usr/share/zoneinfo/\(trimmed)", isDirectory: &isDirectory), !isDirectory.boolValue {
            return trimmed
        }
        return nil
    }

    static func invalidTimeZone(_ raw: String) -> String {
        SL(format: "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", raw)
    }

    // MARK: Group chat

    /// `oc_…` with something after it and no white space.
    static func isGroupChatID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("oc_"), trimmed.count > 3 else { return false }
        return !trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    // MARK: Workspace name

    static let workspaceNameMaxLength = 60
    static let workspaceNameMaxScalars = 128

    /// The dedicated workspace's name as it is saved (nil when blank: the default name), or why
    /// it cannot be: nothing is cut to fit.
    static func workspaceName(_ raw: String) -> Result<String?, ScheduleDefaultsDraft.Invalid> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success(nil) }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return .failure(.init(message: SL("Workspace name cannot contain control characters.")))
        }
        guard trimmed.count <= workspaceNameMaxLength, trimmed.unicodeScalars.count <= workspaceNameMaxScalars else {
            return .failure(.init(message: SL(format: "Workspace name must be at most %d characters.", workspaceNameMaxLength)))
        }
        return .success(trimmed)
    }

    // MARK: Cron expression and interval

    static let maxIntervalMinutes = 10_080

    private static let monthAliases: [String: Int] = [
        "JAN": 1, "FEB": 2, "MAR": 3, "APR": 4, "MAY": 5, "JUN": 6, "JUL": 7, "AUG": 8, "SEP": 9, "OCT": 10, "NOV": 11, "DEC": 12,
    ]
    private static let weekdayAliases: [String: Int] = ["SUN": 0, "MON": 1, "TUE": 2, "WED": 3, "THU": 4, "FRI": 5, "SAT": 6]

    private static func outOfRange(_ field: String, _ value: Int, _ min: Int, _ max: Int) -> String {
        SL(format: "Cron %@ value %@ is out of range (%@–%@).", SL(field), String(value), String(min), String(max))
    }

    /// What is wrong with an interval of `minutes`, or nil (1 minute to a week).
    static func intervalError(minutes: Int) -> String? {
        (1...maxIntervalMinutes).contains(minutes) ? nil : outOfRange("interval", minutes, 1, maxIntervalMinutes)
    }

    /// What is wrong with a 5-field cron expression (or `@daily`-style macro), or nil.
    static func cronError(_ expression: String) -> String? {
        var expanded = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        switch expanded.lowercased() {
        case "@yearly", "@annually": expanded = "0 0 1 1 *"
        case "@monthly": expanded = "0 0 1 * *"
        case "@weekly": expanded = "0 0 * * 0"
        case "@daily", "@midnight": expanded = "0 0 * * *"
        case "@hourly": expanded = "0 * * * *"
        default: break
        }
        let fields = expanded.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard fields.count == 5 else {
            return SL(format: "Cron expression must have 5 fields (minute hour day month weekday); found %d.", fields.count)
        }
        return cronFieldError(fields[0], name: "minute", min: 0, max: 59)
            ?? cronFieldError(fields[1], name: "hour", min: 0, max: 23)
            ?? cronFieldError(fields[2], name: "day-of-month", min: 1, max: 31)
            ?? cronFieldError(fields[3], name: "month", min: 1, max: 12, aliases: monthAliases)
            ?? cronFieldError(fields[4], name: "day-of-week", min: 0, max: 7, aliases: weekdayAliases)
    }

    private static func cronFieldError(_ raw: String, name: String, min: Int, max: Int, aliases: [String: Int] = [:]) -> String? {
        func atom(_ token: String) -> Int? { Int(token) ?? aliases[token.uppercased()] }
        func invalidField(_ token: String) -> String { SL(format: "Invalid cron %@ field: '%@'.", SL(name), token) }
        func invalidStep(_ token: String) -> String { SL(format: "Invalid cron %@ step: '%@'.", SL(name), token) }
        for part in raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            guard !part.isEmpty else { return invalidField(raw) }
            let slash = part.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard slash.count == 1 || slash.count == 2 else { return invalidStep(part) }
            if slash.count == 2 {
                guard let step = Int(slash[1]), step > 0 else { return invalidStep(part) }
            }
            let base = slash[0]
            if base == "*" { continue }
            if base.contains("-") {
                let bounds = base.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2, let low = atom(bounds[0]), let high = atom(bounds[1]) else { return invalidField(part) }
                guard (min...max).contains(low) else { return outOfRange(name, low, min, max) }
                guard (min...max).contains(high) else { return outOfRange(name, high, min, max) }
                guard low <= high else { return invalidField(part) }
            } else {
                guard let single = atom(base) else { return invalidField(part) }
                guard (min...max).contains(single) else { return outOfRange(name, single, min, max) }
            }
        }
        return nil
    }

    // MARK: Title template

    static let maxDateOffsetDays = 366
    static let maxWeekOffsetWeeks = 53
    static let maxTitleFormatLength = 128

    /// What is wrong with a title template (`{{name}}`, `{{date:+1d|MM/dd}}`, `{{time}}`,
    /// `{{weekday}}`, `{{week:-1w}}`, `{{run}}`, `{{agent}}`), or nil.
    static func titleTemplateError(_ template: String) -> String? {
        var index = template.startIndex
        while index < template.endIndex {
            let next = template.index(after: index)
            if template[index] == "{", next < template.endIndex, template[next] == "{" {
                let contentStart = template.index(after: next)
                var scan = contentStart
                var close: String.Index?
                while scan < template.endIndex {
                    let after = template.index(after: scan)
                    if template[scan] == "{", after < template.endIndex, template[after] == "{" {
                        return SL(format: "Title template has an unclosed placeholder: %@", String(template[index..<scan]))
                    }
                    if template[scan] == "}", after < template.endIndex, template[after] == "}" {
                        close = scan
                        break
                    }
                    scan = after
                }
                guard let close else {
                    return SL(format: "Title template has an unclosed placeholder: %@", String(template[index...]))
                }
                let closeEnd = template.index(close, offsetBy: 2)
                if let error = placeholderError(raw: String(template[index..<closeEnd]), inner: String(template[contentStart..<close])) {
                    return error
                }
                index = closeEnd
            } else if template[index] == "}", next < template.endIndex, template[next] == "}" {
                return SL(format: "Title template has an unmatched closing delimiter: %@", "}}")
            } else {
                index = next
            }
        }
        return nil
    }

    private static func placeholderError(raw: String, inner: String) -> String? {
        let empty = SL(format: "Title template contains an empty placeholder: %@", raw)
        guard !inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return empty }
        // The format comes after the first `|`; it may hold `:` (`HH:mm`).
        var left = inner
        var hasFormat = false
        if let pipe = inner.firstIndex(of: "|") {
            left = String(inner[..<pipe])
            let format = String(inner[inner.index(after: pipe)...])
            guard !format.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return SL(format: "Empty format in title template placeholder: %@", raw)
            }
            guard format.utf8.count <= maxTitleFormatLength,
                  !format.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                return SL(format: "Invalid format in title template placeholder: %@", raw)
            }
            hasFormat = true
        }
        var variable = left.trimmingCharacters(in: .whitespacesAndNewlines)
        var argument: String?
        if let colon = left.firstIndex(of: ":") {
            variable = String(left[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
            argument = String(left[left.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !variable.isEmpty else { return empty }
        let unsupportedArgument = SL(format: "Unsupported argument in title template placeholder: %@", raw)
        let unsupportedFormat = SL(format: "Unsupported format in title template placeholder: %@", raw)
        switch variable.lowercased() {
        case "name", "weekday", "run", "agent":
            if argument != nil { return unsupportedArgument }
            if hasFormat { return unsupportedFormat }
        case "date":
            if let argument { return offsetError(argument, unit: "d", maxAbs: maxDateOffsetDays, placeholder: raw) }
        case "time":
            if argument != nil { return unsupportedArgument }
        case "week":
            if hasFormat { return unsupportedFormat }
            if let argument { return offsetError(argument, unit: "w", maxAbs: maxWeekOffsetWeeks, placeholder: raw) }
        default:
            return SL(format: "Unknown variable in title template placeholder: %@", raw)
        }
        return nil
    }

    /// `+3d`, `-1w`: a sign, digits and the unit, no further than `maxAbs`.
    private static func offsetError(_ argument: String, unit: Character, maxAbs: Int, placeholder: String) -> String? {
        let invalid = SL(format: "Invalid offset in title template placeholder: %@", placeholder)
        guard argument.count >= 3, let sign = argument.first, sign == "+" || sign == "-",
              let suffix = argument.last, suffix.lowercased() == String(unit) else { return invalid }
        let digits = argument.dropFirst().dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let magnitude = Int(digits) else { return invalid }
        guard magnitude <= maxAbs else {
            return SL(format: "Offset out of range (max ±%d) in title template placeholder: %@", maxAbs, placeholder)
        }
        return nil
    }
}
