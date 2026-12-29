import Foundation

/// Pure-logic parser, validator, and renderer for Feishu scheduled task topic title templates.
///
/// Supported syntax:
/// - `{{var}}`
/// - `{{var:arg}}`
/// - `{{var|format}}`
/// - `{{var:arg|format}}`
///
/// Variable names are case-insensitive:
/// - `name`: task name
/// - `date`: scheduled date in the task's time zone (default `yyyy-MM-dd`; optional `+Nd`/`-Nd` offset with `|N| <= 366`; optional `|DateFormatter` format)
/// - `time`: scheduled time in the task's time zone (default `HH:mm`; optional `|DateFormatter` format)
/// - `weekday`: localized weekday according to the app's current language (e.g. `周一`…`周日` / `Mon`…`Sun`)
/// - `week`: ISO 8601 week formatted as `YYYY-Www` (optional `+Nw`/`-Nw` offset with `|N| <= 53`)
/// - `run`: 1-based execution index supplied by caller
/// - `agent`: agent display name (e.g. `Claude Code`)
enum FeishuScheduleTitleTemplate {
    static let maxRenderedLength = 120
    static let maxDateOffsetDays = 366
    static let maxWeekOffsetWeeks = 53
    static let maxFormatLength = 128

    struct Context: Sendable {
        var taskName: String
        var scheduledAt: Date
        var timeZone: TimeZone
        var runNumber: Int
        var agentName: String
        /// Optional explicit language override (defaults to `Localization.shared.language.resolved`).
        var language: AppLanguage?

        init(
            taskName: String,
            scheduledAt: Date,
            timeZone: TimeZone = .current,
            runNumber: Int = 1,
            agentName: String,
            language: AppLanguage? = nil
        ) {
            self.taskName = taskName
            self.scheduledAt = scheduledAt
            self.timeZone = timeZone
            self.runNumber = runNumber
            self.agentName = agentName
            self.language = language
        }
    }

    enum ValidationError: LocalizedError, Equatable, Sendable {
        case unmatchedOpenBrace(String)
        case unmatchedCloseBrace(String)
        case emptyPlaceholder(String)
        case unknownVariable(placeholder: String, name: String)
        case unsupportedArgument(placeholder: String, variable: String)
        case unsupportedFormat(placeholder: String, variable: String)
        case invalidOffset(placeholder: String, argument: String)
        case offsetOutOfRange(placeholder: String, argument: String, maxAbs: Int)
        case emptyFormat(placeholder: String)
        case invalidFormat(placeholder: String, format: String)

        var errorDescription: String? {
            switch self {
            case .unmatchedOpenBrace(let fragment):
                return L(format: "Title template has an unclosed placeholder: %@", fragment)
            case .unmatchedCloseBrace(let fragment):
                return L(format: "Title template has an unmatched closing delimiter: %@", fragment)
            case .emptyPlaceholder(let placeholder):
                return L(format: "Title template contains an empty placeholder: %@", placeholder)
            case .unknownVariable(let placeholder, _):
                return L(format: "Unknown variable in title template placeholder: %@", placeholder)
            case .unsupportedArgument(let placeholder, _):
                return L(format: "Unsupported argument in title template placeholder: %@", placeholder)
            case .unsupportedFormat(let placeholder, _):
                return L(format: "Unsupported format in title template placeholder: %@", placeholder)
            case .invalidOffset(let placeholder, _):
                return L(format: "Invalid offset in title template placeholder: %@", placeholder)
            case .offsetOutOfRange(let placeholder, _, let maxAbs):
                return L(format: "Offset out of range (max ±%d) in title template placeholder: %@", maxAbs, placeholder)
            case .emptyFormat(let placeholder):
                return L(format: "Empty format in title template placeholder: %@", placeholder)
            case .invalidFormat(let placeholder, _):
                return L(format: "Invalid format in title template placeholder: %@", placeholder)
            }
        }
    }

    private enum Token: Equatable {
        case literal(String)
        case placeholder(ParsedPlaceholder)
    }

    private enum VariableKind: Equatable {
        case name
        case date(dayOffset: Int, format: String)
        case time(format: String)
        case weekday
        case week(weekOffset: Int)
        case run
        case agent
    }

    private struct ParsedPlaceholder: Equatable {
        let raw: String
        let kind: VariableKind
    }

    static func validate(_ template: String) throws {
        _ = try parse(template)
    }

    static func render(_ template: String, context: Context) throws -> String {
        let tokens = try parse(template)
        let resolvedLanguage = context.language?.resolved ?? Localization.shared.language.resolved
        let locale = resolvedLanguage.locale

        var output = ""
        for token in tokens {
            switch token {
            case .literal(let text):
                output.append(text)
            case .placeholder(let placeholder):
                output.append(evaluate(placeholder.kind, context: context, resolvedLanguage: resolvedLanguage, locale: locale))
            }
        }

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? context.taskName.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        if base.count > maxRenderedLength {
            return String(base.prefix(maxRenderedLength - 1)) + "…"
        }
        return base
    }

    /// Computes a preview of the next topic title for `task` at `nextRunAt`.
    /// Falls back to `defaultTemplate` when `task.titleTemplate` is nil/empty, and to `task.name` on any error.
    static func preview(
        for task: FeishuScheduledTask,
        nextRunAt: Date,
        defaultTemplate: String = FeishuBridgePreferences.defaultScheduleTitleTemplate,
        defaultTimeZoneID: String? = nil,
        systemTimeZone: TimeZone = .current,
        nextRunNumber: Int = 1,
        language: AppLanguage? = nil
    ) -> String {
        let template: String
        if let custom = task.titleTemplate?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            template = custom
        } else {
            template = defaultTemplate
        }
        let context = Context(
            taskName: task.name,
            scheduledAt: nextRunAt,
            timeZone: task.runtimeTimeZone(
                defaultTimeZoneID: defaultTimeZoneID,
                systemTimeZone: systemTimeZone
            ),
            runNumber: max(1, nextRunNumber),
            agentName: task.agent.displayName,
            language: language
        )
        if let rendered = try? render(template, context: context) {
            return rendered
        }
        let fallback = task.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if fallback.count > maxRenderedLength {
            return String(fallback.prefix(maxRenderedLength - 1)) + "…"
        }
        return fallback
    }

    // MARK: - Parsing

    private static func parse(_ template: String) throws -> [Token] {
        var tokens: [Token] = []
        var literal = ""
        var index = template.startIndex

        while index < template.endIndex {
            let nextIndex = template.index(after: index)
            if template[index] == "{", nextIndex < template.endIndex, template[nextIndex] == "{" {
                if !literal.isEmpty {
                    tokens.append(.literal(literal))
                    literal = ""
                }
                let contentStart = template.index(after: nextIndex)
                var scan = contentStart
                var closeStart: String.Index?

                while scan < template.endIndex {
                    let afterScan = template.index(after: scan)
                    if template[scan] == "{", afterScan < template.endIndex, template[afterScan] == "{" {
                        let fragment = String(template[index..<scan])
                        throw ValidationError.unmatchedOpenBrace(fragment)
                    }
                    if template[scan] == "}", afterScan < template.endIndex, template[afterScan] == "}" {
                        closeStart = scan
                        break
                    }
                    scan = afterScan
                }

                guard let close = closeStart else {
                    let fragment = String(template[index...])
                    throw ValidationError.unmatchedOpenBrace(fragment)
                }

                let closeEnd = template.index(close, offsetBy: 2)
                let rawPlaceholder = String(template[index..<closeEnd])
                let inner = String(template[contentStart..<close])
                let parsed = try parsePlaceholder(raw: rawPlaceholder, inner: inner)
                tokens.append(.placeholder(parsed))
                index = closeEnd
            } else if template[index] == "}", nextIndex < template.endIndex, template[nextIndex] == "}" {
                throw ValidationError.unmatchedCloseBrace("}}")
            } else {
                literal.append(template[index])
                index = nextIndex
            }
        }

        if !literal.isEmpty {
            tokens.append(.literal(literal))
        }
        return tokens
    }

    private static func parsePlaceholder(raw: String, inner: String) throws -> ParsedPlaceholder {
        let trimmedInner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInner.isEmpty else {
            throw ValidationError.emptyPlaceholder(raw)
        }

        // Split on the first `|` first because DateFormatter patterns after `|` may contain `:` (e.g. `HH:mm`).
        let leftPart: String
        let formatPart: String?
        if let pipeIdx = inner.firstIndex(of: "|") {
            leftPart = String(inner[..<pipeIdx])
            let rawFormat = String(inner[inner.index(after: pipeIdx)...])
            guard !rawFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.emptyFormat(placeholder: raw)
            }
            guard rawFormat.utf8.count <= maxFormatLength,
                  !rawFormat.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw ValidationError.invalidFormat(placeholder: raw, format: rawFormat)
            }
            formatPart = rawFormat
        } else {
            leftPart = inner
            formatPart = nil
        }

        let varPart: String
        let argPart: String?
        if let colonIdx = leftPart.firstIndex(of: ":") {
            varPart = String(leftPart[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            argPart = String(leftPart[leftPart.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            varPart = leftPart.trimmingCharacters(in: .whitespacesAndNewlines)
            argPart = nil
        }

        guard !varPart.isEmpty else {
            throw ValidationError.emptyPlaceholder(raw)
        }

        let normalizedVar = varPart.lowercased()
        switch normalizedVar {
        case "name":
            if argPart != nil {
                throw ValidationError.unsupportedArgument(placeholder: raw, variable: normalizedVar)
            }
            if formatPart != nil {
                throw ValidationError.unsupportedFormat(placeholder: raw, variable: normalizedVar)
            }
            return ParsedPlaceholder(raw: raw, kind: .name)

        case "date":
            let offset: Int
            if let argPart {
                offset = try parseOffset(argPart, unit: "d", maxAbs: maxDateOffsetDays, placeholder: raw)
            } else {
                offset = 0
            }
            let fmt = formatPart ?? "yyyy-MM-dd"
            return ParsedPlaceholder(raw: raw, kind: .date(dayOffset: offset, format: fmt))

        case "time":
            if argPart != nil {
                throw ValidationError.unsupportedArgument(placeholder: raw, variable: normalizedVar)
            }
            let fmt = formatPart ?? "HH:mm"
            return ParsedPlaceholder(raw: raw, kind: .time(format: fmt))

        case "weekday":
            if argPart != nil {
                throw ValidationError.unsupportedArgument(placeholder: raw, variable: normalizedVar)
            }
            if formatPart != nil {
                throw ValidationError.unsupportedFormat(placeholder: raw, variable: normalizedVar)
            }
            return ParsedPlaceholder(raw: raw, kind: .weekday)

        case "week":
            if formatPart != nil {
                throw ValidationError.unsupportedFormat(placeholder: raw, variable: normalizedVar)
            }
            let offset: Int
            if let argPart {
                offset = try parseOffset(argPart, unit: "w", maxAbs: maxWeekOffsetWeeks, placeholder: raw)
            } else {
                offset = 0
            }
            return ParsedPlaceholder(raw: raw, kind: .week(weekOffset: offset))

        case "run":
            if argPart != nil {
                throw ValidationError.unsupportedArgument(placeholder: raw, variable: normalizedVar)
            }
            if formatPart != nil {
                throw ValidationError.unsupportedFormat(placeholder: raw, variable: normalizedVar)
            }
            return ParsedPlaceholder(raw: raw, kind: .run)

        case "agent":
            if argPart != nil {
                throw ValidationError.unsupportedArgument(placeholder: raw, variable: normalizedVar)
            }
            if formatPart != nil {
                throw ValidationError.unsupportedFormat(placeholder: raw, variable: normalizedVar)
            }
            return ParsedPlaceholder(raw: raw, kind: .agent)

        default:
            throw ValidationError.unknownVariable(placeholder: raw, name: varPart)
        }
    }

    private static func parseOffset(_ rawArg: String, unit: Character, maxAbs: Int, placeholder: String) throws -> Int {
        guard rawArg.count >= 3,
              let signChar = rawArg.first,
              (signChar == "+" || signChar == "-"),
              let suffixChar = rawArg.last,
              suffixChar.lowercased() == String(unit) else {
            throw ValidationError.invalidOffset(placeholder: placeholder, argument: rawArg)
        }
        let digits = rawArg.dropFirst().dropLast()
        guard !digits.isEmpty,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let magnitude = Int(digits) else {
            throw ValidationError.invalidOffset(placeholder: placeholder, argument: rawArg)
        }
        guard magnitude <= maxAbs else {
            throw ValidationError.offsetOutOfRange(placeholder: placeholder, argument: rawArg, maxAbs: maxAbs)
        }
        return signChar == "-" ? -magnitude : magnitude
    }

    // MARK: - Evaluation

    private static func evaluate(
        _ kind: VariableKind,
        context: Context,
        resolvedLanguage: AppLanguage,
        locale: Locale
    ) -> String {
        switch kind {
        case .name:
            return context.taskName

        case .date(let dayOffset, let format):
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = context.timeZone
            let targetDate: Date
            if dayOffset != 0 {
                targetDate = cal.date(byAdding: .day, value: dayOffset, to: context.scheduledAt) ?? context.scheduledAt
            } else {
                targetDate = context.scheduledAt
            }
            let df = DateFormatter()
            df.calendar = cal
            df.timeZone = context.timeZone
            df.locale = locale
            df.dateFormat = format
            return df.string(from: targetDate)

        case .time(let format):
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = context.timeZone
            let df = DateFormatter()
            df.calendar = cal
            df.timeZone = context.timeZone
            df.locale = locale
            df.dateFormat = format
            return df.string(from: context.scheduledAt)

        case .weekday:
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = context.timeZone
            // Foundation weekday: 1 = Sunday ... 7 = Saturday.
            let wd = cal.component(.weekday, from: context.scheduledAt)
            return localizedWeekday(foundationWeekday: wd, language: resolvedLanguage)

        case .week(let weekOffset):
            var isoCal = Calendar(identifier: .iso8601)
            isoCal.timeZone = context.timeZone
            let targetDate: Date
            if weekOffset != 0 {
                targetDate = isoCal.date(byAdding: .weekOfYear, value: weekOffset, to: context.scheduledAt) ?? context.scheduledAt
            } else {
                targetDate = context.scheduledAt
            }
            let comps = isoCal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: targetDate)
            let isoYear = comps.yearForWeekOfYear ?? 1970
            let isoWeek = comps.weekOfYear ?? 1
            return String(format: "%04d-W%02d", isoYear, isoWeek)

        case .run:
            return String(max(1, context.runNumber))

        case .agent:
            return context.agentName
        }
    }

    private static func localizedWeekday(foundationWeekday: Int, language: AppLanguage) -> String {
        let englishNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let chineseFallback = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let idx = max(0, min(6, foundationWeekday - 1))
        let english = englishNames[idx]
        if language == .simplifiedChinese {
            return Localization.shared.chinese[english] ?? chineseFallback[idx]
        }
        return english
    }
}
