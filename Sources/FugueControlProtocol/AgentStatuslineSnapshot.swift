import CoreFoundation
import Darwin
import Foundation
import os

/// Quota window captured from a local coding-agent `statusLine` stdin payload
/// (Claude Code `rate_limits.five_hour`/`seven_day`, or Antigravity `quota` buckets).
public struct AgentStatuslineQuotaWindow: Equatable, Codable, Sendable {
    /// Window length in minutes (e.g. `300` for 5h, `10_080` for 7d).
    public var windowMinutes: Int
    /// Used percentage in `0...100` (floating point preserved for exact dedupe; rounded at display time).
    public var usedPercent: Double
    /// Reset deadline as Unix epoch milliseconds, when reported.
    public var resetsAtMs: Int64?
    /// True when `resetsAtMs` was derived from a relative `reset_in_seconds` rather than an absolute timestamp.
    public var resetRelative: Bool

    public init(
        windowMinutes: Int,
        usedPercent: Double,
        resetsAtMs: Int64? = nil,
        resetRelative: Bool = false
    ) {
        self.windowMinutes = windowMinutes
        self.usedPercent = usedPercent
        self.resetsAtMs = resetsAtMs
        self.resetRelative = resetRelative
    }

    public var resetsAtDate: Date? {
        guard let resetsAtMs, resetsAtMs > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(resetsAtMs) / 1000.0)
    }
}

/// Normalized local statusLine snapshot persisted per Fugue pane (zero network calls).
/// Shared between the lightweight `FugueCLI` (`fugue __internal statusline`) writer
/// and the `Fugue` GUI Feishu card footer reader.
public struct AgentStatuslineSnapshot: Equatable, Codable, Sendable {
    /// `"claude"` or `"agy"` when known.
    public var agent: String?
    /// `context_window.used_percentage`, clamped to `0...100`.
    public var contextPercent: Double?
    /// `context_window.context_window_size` in tokens (`> 0`).
    public var contextWindowTokens: Int?
    /// Active 5-hour quota window (Claude `rate_limits.five_hour` or routed Antigravity 5h bucket).
    public var fiveHour: AgentStatuslineQuotaWindow?
    /// Active 7-day / weekly quota window (Claude `rate_limits.seven_day` or routed Antigravity weekly bucket).
    public var sevenDay: AgentStatuslineQuotaWindow?
    /// All non-disabled Antigravity quota buckets, keyed by normalized bucket id (e.g. `gemini-neon-5h`, `3p-5h`).
    public var quotaBuckets: [String: AgentStatuslineQuotaWindow]?
    /// `model.id` reported by the agent.
    public var model: String?
    /// `model.display_name` reported by the agent (used for Antigravity model family compatibility).
    public var modelDisplayName: String?
    /// Agent-native `session_id` (populated for Claude Code; omitted for Antigravity).
    public var sessionID: String?
    /// `transcript_path` when reported.
    public var transcriptPath: String?
    /// Local capture timestamp in Unix epoch milliseconds.
    public var timestampMs: Int64

    public init(
        agent: String? = nil,
        contextPercent: Double? = nil,
        contextWindowTokens: Int? = nil,
        fiveHour: AgentStatuslineQuotaWindow? = nil,
        sevenDay: AgentStatuslineQuotaWindow? = nil,
        quotaBuckets: [String: AgentStatuslineQuotaWindow]? = nil,
        model: String? = nil,
        modelDisplayName: String? = nil,
        sessionID: String? = nil,
        transcriptPath: String? = nil,
        timestampMs: Int64
    ) {
        self.agent = agent
        self.contextPercent = contextPercent
        self.contextWindowTokens = contextWindowTokens
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.quotaBuckets = quotaBuckets
        self.model = model
        self.modelDisplayName = modelDisplayName
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.timestampMs = timestampMs
    }

    public var hasQuota: Bool {
        fiveHour != nil || sevenDay != nil || (quotaBuckets?.isEmpty == false)
    }

    public var hasDisplayableMetrics: Bool {
        contextPercent != nil || contextWindowTokens != nil || hasQuota
    }
}

// MARK: - Payload Parsing & Model Compatibility

extension AgentStatuslineSnapshot {
    public static let staleTTLMs: Int64 = 10 * 60 * 1000
    public static let writeDedupeMs: Int64 = 30 * 1000
    private static let relativeResetJitterMs: Int64 = 1000

    private static let geminiCodenameVariants = ["argon", "neon", "helium", "hydrogen", "carbon"]
    private static let geminiTierVariants = ["flash", "pro"]
    private static let effortSuffixTokens: Set<String> = ["low", "medium", "high", "xhigh", "max", "thinking"]
    private static let fiveHourTokens: Set<String> = ["5h", "fivehour", "five-hour", "five_hour"]
    private static let weeklyTokens: Set<String> = ["weekly", "7d", "sevenday", "seven-day", "seven_day"]

    /// Parses raw stdin JSON from Claude Code or Antigravity (`agy`) `statusLine.command`.
    /// Tolerates missing or non-numeric individual fields; returns `nil` only when the payload is not a JSON object.
    public static func parse(
        data: Data,
        agentHint: String? = nil,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> AgentStatuslineSnapshot? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data),
              let root = json as? [String: Any] else {
            return nil
        }
        return parse(object: root, agentHint: agentHint, nowMs: nowMs)
    }

    public static func parse(
        object root: [String: Any],
        agentHint: String? = nil,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> AgentStatuslineSnapshot {
        let normalizedHint = normalizeAgentHint(agentHint)
        let product = (root["product"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAntigravity = product == "antigravity" || normalizedHint == "agy"
        let resolvedAgent: String? = isAntigravity ? "agy" : (normalizedHint ?? "claude")

        let cw = root["context_window"] as? [String: Any]
        let rl = root["rate_limits"] as? [String: Any]
        let fiveObj = rl?["five_hour"] as? [String: Any]
        let sevenObj = rl?["seven_day"] as? [String: Any]
        let modelObj = root["model"] as? [String: Any]

        var validWindowTokens: Int?
        if let rawWin = finiteNumber(cw?["context_window_size"]), rawWin > 0 {
            validWindowTokens = Int(rawWin.rounded())
        }

        // Antigravity emits placeholder context_window_size=0, used_percentage=0 during startup/resume
        // before the model window is ready; skip placeholder 0% so card footers do not show bogus 0%.
        var contextPercent: Double?
        if !isAntigravity || validWindowTokens != nil {
            contextPercent = clampedPercent(cw?["used_percentage"])
        }

        var fiveHour: AgentStatuslineQuotaWindow?
        if let pct = clampedPercent(fiveObj?["used_percentage"]) {
            fiveHour = AgentStatuslineQuotaWindow(
                windowMinutes: 300,
                usedPercent: pct,
                resetsAtMs: parseResetsAtMs(fiveObj?["resets_at"]),
                resetRelative: false
            )
        }

        var sevenDay: AgentStatuslineQuotaWindow?
        if let pct = clampedPercent(sevenObj?["used_percentage"]) {
            sevenDay = AgentStatuslineQuotaWindow(
                windowMinutes: 10_080,
                usedPercent: pct,
                resetsAtMs: parseResetsAtMs(sevenObj?["resets_at"]),
                resetRelative: false
            )
        }

        var quotaBuckets: [String: AgentStatuslineQuotaWindow]?
        if fiveObj == nil && sevenObj == nil,
           let quotaDict = root["quota"] as? [String: Any] {
            let routed = parseAntigravityQuota(quotaDict, modelObj: modelObj, nowMs: nowMs)
            fiveHour = routed.fiveHour
            sevenDay = routed.sevenDay
            quotaBuckets = routed.buckets
        }

        let modelID = nonEmptyString(modelObj?["id"])
        let modelDisplayName = nonEmptyString(modelObj?["display_name"])
        let transcriptPath = nonEmptyString(root["transcript_path"])
        let sessionID = isAntigravity ? nil : nonEmptyString(root["session_id"])

        return AgentStatuslineSnapshot(
            agent: resolvedAgent,
            contextPercent: contextPercent,
            contextWindowTokens: validWindowTokens,
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            quotaBuckets: quotaBuckets,
            model: modelID,
            modelDisplayName: modelDisplayName,
            sessionID: sessionID,
            transcriptPath: transcriptPath,
            timestampMs: nowMs
        )
    }

    /// Checks whether a cached snapshot's model is compatible with the pane's active transcript model.
    /// Returns `true` when either side lacks model metadata so sessions without transcript model keep working.
    public static func isModelCompatible(
        agent: String,
        snapshotModel: String?,
        snapshotDisplayName: String? = nil,
        expectedModel: String?
    ) -> Bool {
        let expected = expectedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !expected.isEmpty else { return true }
        let candidates = [snapshotModel, snapshotDisplayName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return true }

        let normalizedAgent = normalizeAgentHint(agent) ?? agent.lowercased()
        for snap in candidates {
            if snap.caseInsensitiveCompare(expected) == .orderedSame {
                return true
            }
            if normalizedAgent == "agy" {
                let a = normalizeAntigravityModelKey(snap)
                let b = normalizeAntigravityModelKey(expected)
                if !a.isEmpty && a == b {
                    return true
                }
            } else {
                let snapFamily = claudeModelFamily(snap)
                let expectedFamily = claudeModelFamily(expected)
                if let snapFamily, let expectedFamily {
                    if snapFamily == expectedFamily { return true }
                } else {
                    return true
                }
            }
        }
        return false
    }

    /// Returns a copy with expired `fiveHour` / `sevenDay` windows stripped at `nowMs`.
    /// Relative windows that were active when written receive one `writeDedupeMs` grace period
    /// so a deduped identical frame does not cause premature expiry before the reported deadline.
    public func pruningExpiredWindows(nowMs: Int64) -> AgentStatuslineSnapshot {
        var copy = self
        let effectiveNow = max(nowMs, timestampMs)
        if let window = copy.fiveHour, isWindowExpired(window, snapshotTimestampMs: timestampMs, effectiveNowMs: effectiveNow) {
            copy.fiveHour = nil
        }
        if let window = copy.sevenDay, isWindowExpired(window, snapshotTimestampMs: timestampMs, effectiveNowMs: effectiveNow) {
            copy.sevenDay = nil
        }
        if let buckets = copy.quotaBuckets {
            let filtered = buckets.filter { !isWindowExpired($0.value, snapshotTimestampMs: timestampMs, effectiveNowMs: effectiveNow) }
            copy.quotaBuckets = filtered.isEmpty ? nil : filtered
        }
        return copy
    }

    private func isWindowExpired(
        _ window: AgentStatuslineQuotaWindow,
        snapshotTimestampMs: Int64,
        effectiveNowMs: Int64
    ) -> Bool {
        guard let resetsAtMs = window.resetsAtMs else { return false }
        let grace: Int64 = (window.resetRelative && resetsAtMs > snapshotTimestampMs) ? Self.writeDedupeMs : 0
        return resetsAtMs <= effectiveNowMs - grace
    }

    /// True when `previous` (already on disk) has equivalent content to `self` within `dedupeMs`,
    /// accounting for ±1s jitter and linear drift on relative `reset_in_seconds` deadlines.
    public func isDuplicateOf(_ previous: AgentStatuslineSnapshot, dedupeMs: Int64 = writeDedupeMs) -> Bool {
        let age = timestampMs - previous.timestampMs
        guard age >= 0, age < dedupeMs else { return false }
        guard agent == previous.agent,
              contextPercent == previous.contextPercent,
              contextWindowTokens == previous.contextWindowTokens,
              model == previous.model,
              modelDisplayName == previous.modelDisplayName,
              sessionID == previous.sessionID,
              transcriptPath == previous.transcriptPath else {
            return false
        }
        guard windowsEquivalentForDedupe(previous: previous.fiveHour, next: fiveHour, nextTs: timestampMs, age: age),
              windowsEquivalentForDedupe(previous: previous.sevenDay, next: sevenDay, nextTs: timestampMs, age: age),
              bucketsEquivalentForDedupe(previous: previous.quotaBuckets, next: quotaBuckets, nextTs: timestampMs, age: age) else {
            return false
        }
        return true
    }

    public func isAccountQuotaDuplicateOf(_ previous: AgentStatuslineSnapshot, dedupeMs: Int64 = writeDedupeMs) -> Bool {
        let age = timestampMs - previous.timestampMs
        guard age >= 0, age < dedupeMs else { return false }
        guard agent == previous.agent,
              model == previous.model,
              modelDisplayName == previous.modelDisplayName else {
            return false
        }
        return windowsEquivalentForDedupe(previous: previous.fiveHour, next: fiveHour, nextTs: timestampMs, age: age)
            && windowsEquivalentForDedupe(previous: previous.sevenDay, next: sevenDay, nextTs: timestampMs, age: age)
            && bucketsEquivalentForDedupe(previous: previous.quotaBuckets, next: quotaBuckets, nextTs: timestampMs, age: age)
    }

    public func forAccountStore() -> AgentStatuslineSnapshot {
        AgentStatuslineSnapshot(
            agent: agent,
            contextPercent: nil,
            contextWindowTokens: nil,
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            quotaBuckets: quotaBuckets,
            model: model,
            modelDisplayName: modelDisplayName,
            sessionID: nil,
            transcriptPath: nil,
            timestampMs: timestampMs
        )
    }

    private func bucketsEquivalentForDedupe(
        previous: [String: AgentStatuslineQuotaWindow]?,
        next: [String: AgentStatuslineQuotaWindow]?,
        nextTs: Int64,
        age: Int64
    ) -> Bool {
        let prevEmpty = previous?.isEmpty ?? true
        let nextEmpty = next?.isEmpty ?? true
        if prevEmpty && nextEmpty { return true }
        guard let lhs = previous, let rhs = next, lhs.count == rhs.count else { return false }
        return lhs.allSatisfy { key, prevWindow in
            guard let nextWindow = rhs[key] else { return false }
            return windowsEquivalentForDedupe(previous: prevWindow, next: nextWindow, nextTs: nextTs, age: age)
        }
    }

    private func windowsEquivalentForDedupe(
        previous: AgentStatuslineQuotaWindow?,
        next: AgentStatuslineQuotaWindow?,
        nextTs: Int64,
        age: Int64
    ) -> Bool {
        switch (previous, next) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            guard lhs.windowMinutes == rhs.windowMinutes,
                  lhs.usedPercent == rhs.usedPercent,
                  lhs.resetRelative == rhs.resetRelative else {
                return false
            }
            if lhs.resetRelative && rhs.resetRelative {
                guard let prevReset = lhs.resetsAtMs, prevReset > 0,
                      let nextReset = rhs.resetsAtMs, nextReset > 0 else {
                    return lhs.resetsAtMs == rhs.resetsAtMs
                }
                let prevExpired = prevReset <= nextTs
                let nextExpired = nextReset <= nextTs
                if prevExpired != nextExpired { return false }
                if prevExpired && nextExpired { return true }
                return nextReset >= prevReset - Self.relativeResetJitterMs
                    && nextReset <= prevReset + age + Self.relativeResetJitterMs
            }
            return lhs.resetsAtMs == rhs.resetsAtMs
        default:
            return false
        }
    }

    // MARK: - Private Parsing Helpers

    private enum QuotaWindowKind {
        case fiveHour
        case weekly
    }

    private struct AntigravityQuotaEntry {
        let key: String
        let windowMinutes: Int
        let usedPercent: Double
        let resetsAtMs: Int64?
        let resetRelative: Bool
    }

    static func normalizedAccountAgent(_ raw: String?) -> String? {
        switch normalizeAgentHint(raw) {
        case "claude": return "claude"
        case "agy": return "agy"
        default: return nil
        }
    }

    private static func normalizeAgentHint(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed {
        case "claude", "claude-code", "claudecode":
            return "claude"
        case "agy", "antigravity", "antigravity-cli":
            return "agy"
        default:
            return trimmed
        }
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private static func isTrueBoolean(_ value: Any?) -> Bool {
        guard let num = value as? NSNumber,
              CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return false
        }
        return num.boolValue
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let str = value as? String, !str.isEmpty else { return nil }
        return str
    }

    private static func clampedPercent(_ value: Any?) -> Double? {
        guard let n = finiteNumber(value) else { return nil }
        if n < 0 { return 0 }
        if n > 100 { return 100 }
        return n
    }

    private static func usedPercentFromRemainingFraction(_ value: Any?) -> Double? {
        guard let n = finiteNumber(value) else { return nil }
        let remaining = min(1.0, max(0.0, n))
        let pct = ((1.0 - remaining) * 1_000_000.0).rounded() / 10_000.0
        return min(100.0, max(0.0, pct))
    }

    /// Parses `resets_at` / `reset_time` supporting Unix seconds (`< 1e12`), Unix ms, and ISO-8601 strings.
    private static func parseResetsAtMs(_ value: Any?) -> Int64? {
        if let n = finiteNumber(value) {
            guard n > 0 else { return nil }
            let ms = n < 1e12 ? (n * 1000.0).rounded() : n.rounded()
            guard ms.isFinite, ms > 0, ms < Double(Int64.max) else { return nil }
            return Int64(ms)
        }
        if let str = value as? String, str.count >= 11, str.contains("T") {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: str), date.timeIntervalSince1970 > 0 {
                return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
            }
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            if let date = standard.date(from: str), date.timeIntervalSince1970 > 0 {
                return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
            }
        }
        return nil
    }

    private static func alphanumericTokens(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in raw.lowercased().unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
            if isAlnum {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func keySegments(_ key: String) -> [String] {
        key.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
    }

    private static func hasAdjacentTokens(_ tokens: [String], _ first: String, _ second: String) -> Bool {
        guard tokens.count >= 2 else { return false }
        for i in 0..<(tokens.count - 1) where tokens[i] == first && tokens[i + 1] == second {
            return true
        }
        return false
    }

    private static func matchesWindowKey(_ key: String, kind: QuotaWindowKind) -> Bool {
        let segs = keySegments(key)
        switch kind {
        case .fiveHour:
            return segs.contains("5h") || segs.contains("fivehour") || hasAdjacentTokens(segs, "five", "hour")
        case .weekly:
            return segs.contains("weekly") || segs.contains("7d") || segs.contains("sevenday") || hasAdjacentTokens(segs, "seven", "day")
        }
    }

    private static func isGenericWindowKey(_ key: String, kind: QuotaWindowKind) -> Bool {
        switch kind {
        case .fiveHour: return fiveHourTokens.contains(key)
        case .weekly: return weeklyTokens.contains(key)
        }
    }

    private static func isCanonicalFamilyWindowKey(_ key: String, families: [String], kind: QuotaWindowKind) -> Bool {
        let suffixes = kind == .fiveHour ? fiveHourTokens : weeklyTokens
        for family in families {
            for sep in ["-", "_"] {
                let prefix = family + sep
                if key.hasPrefix(prefix) {
                    let rest = String(key.dropFirst(prefix.count))
                    if suffixes.contains(rest) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func normalizeAntigravityModelKey(_ raw: String) -> String {
        var tokens = alphanumericTokens(raw)
        while tokens.count > 1, let last = tokens.last, effortSuffixTokens.contains(last) {
            tokens.removeLast()
        }
        if tokens.count >= 3, tokens[0] == "gemini", tokens[1] == "pro", tokens[2] == "orchestrator" {
            tokens.removeFirst(2)
        } else if tokens.count >= 2, tokens[0] == "gemini", tokens[1] == "orchestrator" {
            tokens.removeFirst(1)
        }
        if tokens == ["orchestrator", "g1", "pro"] {
            return "orchestrator argon"
        }
        return tokens.joined(separator: " ")
    }

    private static func claudeModelFamily(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasSuffix("]"), let open = cleaned.lastIndex(of: "[") {
            cleaned = String(cleaned[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lower = cleaned.lowercased()
        guard !lower.isEmpty, lower != "default", lower != "auto", lower != "opusplan" else {
            return nil
        }
        let tokens = Set(alphanumericTokens(lower))
        let matches = ["fable", "opus", "sonnet", "haiku"].filter { tokens.contains($0) }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func pickMostConstrained(
        _ entries: [AntigravityQuotaEntry],
        nowMs: Int64
    ) -> AntigravityQuotaEntry? {
        guard !entries.isEmpty else { return nil }
        return entries.sorted { lhs, rhs in
            let lhsActive = lhs.resetsAtMs == nil || (lhs.resetsAtMs ?? 0) > nowMs
            let rhsActive = rhs.resetsAtMs == nil || (rhs.resetsAtMs ?? 0) > nowMs
            if lhsActive != rhsActive { return lhsActive }
            if lhs.usedPercent != rhs.usedPercent { return lhs.usedPercent > rhs.usedPercent }
            return lhs.key < rhs.key
        }.first
    }

    private static func pickAntigravityBucket(
        entries: [AntigravityQuotaEntry],
        kind: QuotaWindowKind,
        modelHint: String,
        nowMs: Int64
    ) -> AgentStatuslineQuotaWindow? {
        let windowEntries = entries.filter { matchesWindowKey($0.key, kind: kind) }
        guard !windowEntries.isEmpty else { return nil }

        let hintTokens = alphanumericTokens(modelHint)
        let hintSet = Set(hintTokens)
        let isClaude = !hintSet.isDisjoint(with: ["claude", "opus", "sonnet", "haiku", "anthropic"])
        let isOpenAI = !hintSet.isDisjoint(with: ["gpt", "openai"])
        let isThirdParty = isClaude || isOpenAI
        let isGemini = !isThirdParty && !hintSet.isDisjoint(with: ["gemini", "orchestrator"])

        let generic = windowEntries.filter { isGenericWindowKey($0.key, kind: kind) }

        func toWindow(_ entry: AntigravityQuotaEntry?) -> AgentStatuslineQuotaWindow? {
            guard let entry else { return nil }
            return AgentStatuslineQuotaWindow(
                windowMinutes: entry.windowMinutes,
                usedPercent: entry.usedPercent,
                resetsAtMs: entry.resetsAtMs,
                resetRelative: entry.resetRelative
            )
        }

        if isThirdParty {
            if isClaude && !isOpenAI {
                let claudeCanonical = windowEntries.filter {
                    isCanonicalFamilyWindowKey($0.key, families: ["claude", "anthropic"], kind: kind)
                }
                if !claudeCanonical.isEmpty { return toWindow(pickMostConstrained(claudeCanonical, nowMs: nowMs)) }
            } else if isOpenAI && !isClaude {
                let openAICanonical = windowEntries.filter {
                    isCanonicalFamilyWindowKey($0.key, families: ["gpt", "openai"], kind: kind)
                }
                if !openAICanonical.isEmpty { return toWindow(pickMostConstrained(openAICanonical, nowMs: nowMs)) }
            }
            let canonical3p = windowEntries.filter {
                isCanonicalFamilyWindowKey($0.key, families: ["3p"], kind: kind)
            }
            if !canonical3p.isEmpty { return toWindow(pickMostConstrained(canonical3p, nowMs: nowMs)) }
            if !generic.isEmpty { return toWindow(pickMostConstrained(generic, nowMs: nowMs)) }
            return nil
        }

        if isGemini {
            var matchedCodenames = geminiCodenameVariants.filter { hintSet.contains($0) }
            if matchedCodenames.isEmpty,
               hintSet.contains("orchestrator"),
               (hintSet.contains("g1pro") || hasAdjacentTokens(hintTokens, "g1", "pro")) {
                matchedCodenames.append("argon")
            }
            let variantsToCheck = matchedCodenames.isEmpty
                ? geminiTierVariants.filter { hintSet.contains($0) }
                : matchedCodenames
            for variant in variantsToCheck {
                let variantMatches = windowEntries.filter { entry in
                    (entry.key == "gemini" || entry.key.hasPrefix("gemini-") || entry.key.hasPrefix("gemini_"))
                        && keySegments(entry.key).contains(variant)
                }
                if !variantMatches.isEmpty {
                    return toWindow(pickMostConstrained(variantMatches, nowMs: nowMs))
                }
            }
            let canonicalGemini = windowEntries.filter {
                isCanonicalFamilyWindowKey($0.key, families: ["gemini"], kind: kind)
            }
            if !canonicalGemini.isEmpty { return toWindow(pickMostConstrained(canonicalGemini, nowMs: nowMs)) }
            if !generic.isEmpty { return toWindow(pickMostConstrained(generic, nowMs: nowMs)) }
            return nil
        }

        if !generic.isEmpty { return toWindow(pickMostConstrained(generic, nowMs: nowMs)) }
        return nil
    }

    private static func antigravityBucketWindowMinutes(key: String, bucket: [String: Any]) -> Int? {
        for field in ["window_minutes", "windowMinutes", "windowDurationMins"] {
            if let num = finiteNumber(bucket[field]) {
                let mins = Int(num.rounded())
                if mins > 0 { return mins }
            }
        }
        if matchesWindowKey(key, kind: .fiveHour) { return 300 }
        if matchesWindowKey(key, kind: .weekly) { return 10_080 }
        return nil
    }

    private static func parseAntigravityQuota(
        _ quotaDict: [String: Any],
        modelObj: [String: Any]?,
        nowMs: Int64
    ) -> (fiveHour: AgentStatuslineQuotaWindow?, sevenDay: AgentStatuslineQuotaWindow?, buckets: [String: AgentStatuslineQuotaWindow]?) {
        var entries: [AntigravityQuotaEntry] = []
        var buckets: [String: AgentStatuslineQuotaWindow] = [:]
        for (rawKey, rawValue) in quotaDict {
            guard let bucket = rawValue as? [String: Any] else { continue }
            if isTrueBoolean(bucket["disabled"]) { continue }
            guard let usedPercent = usedPercentFromRemainingFraction(bucket["remaining_fraction"]) else { continue }
            var resetMs = parseResetsAtMs(bucket["reset_time"])
            var resetRelative = false
            if resetMs == nil, let resetInSec = finiteNumber(bucket["reset_in_seconds"]) {
                let rawDouble = Double(nowMs) + resetInSec * 1000.0
                if resetInSec <= 0 {
                    if nowMs >= 1 {
                        if rawDouble.isFinite && rawDouble >= 1.0 && rawDouble <= Double(nowMs) {
                            resetMs = Int64(rawDouble.rounded())
                        } else if rawDouble.isFinite && rawDouble > Double(nowMs) {
                            resetMs = nowMs
                        } else {
                            resetMs = 1
                        }
                    }
                } else if rawDouble.isFinite && rawDouble > 0 && rawDouble < Double(Int64.max) {
                    resetMs = Int64(rawDouble.rounded())
                }
                if resetMs != nil { resetRelative = true }
            }
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty,
                  let windowMinutes = antigravityBucketWindowMinutes(key: key, bucket: bucket) else {
                continue
            }
            buckets[key] = AgentStatuslineQuotaWindow(
                windowMinutes: windowMinutes,
                usedPercent: usedPercent,
                resetsAtMs: resetMs,
                resetRelative: resetRelative
            )
            entries.append(AntigravityQuotaEntry(
                key: key,
                windowMinutes: windowMinutes,
                usedPercent: usedPercent,
                resetsAtMs: resetMs,
                resetRelative: resetRelative
            ))
        }
        guard !entries.isEmpty else { return (nil, nil, nil) }
        let modelHint = "\(nonEmptyString(modelObj?["id"]) ?? "") \(nonEmptyString(modelObj?["display_name"]) ?? "")".lowercased()
        return (
            fiveHour: pickAntigravityBucket(entries: entries, kind: .fiveHour, modelHint: modelHint, nowMs: nowMs),
            sevenDay: pickAntigravityBucket(entries: entries, kind: .weekly, modelHint: modelHint, nowMs: nowMs),
            buckets: buckets.isEmpty ? nil : buckets
        )
    }
}

// MARK: - Local File Store & Stat Cache

public enum AgentStatuslineStore: Sendable {
    public static let directoryEnvKey = "FUGUE_STATUSLINE_DIR"
    public static let directoryName = "statusline"
    public static let accountsDirectoryName = "accounts"
    public static let fileBasename = "latest.json"

    /// Resolves the shared local statusline snapshot directory:
    /// `FUGUE_STATUSLINE_DIR` (when absolute), else `<stateDir>/statusline` when a Fugue state dir
    /// is configured, else `~/Library/Application Support/Fugue/statusline`.
    public static func defaultDirectory(
        stateDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment[directoryEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"),
           !raw.contains("\0") {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        if let stateDir {
            return stateDir.appendingPathComponent(directoryName, isDirectory: true)
        }
        return FugueStateDirectory.effectiveHomeDirectoryURL(environment: environment)
            .appendingPathComponent("Library/Application Support/Fugue", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Normalizes `FUGUE_PANE` (with or without `"block:"` prefix) into a safe lowercase UUID directory key.
    public static func normalizedPaneKey(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("block:") {
            trimmed = String(trimmed.dropFirst("block:".count))
        }
        guard let uuid = UUID(uuidString: trimmed) else { return nil }
        return uuid.uuidString.lowercased()
    }

    public static func paneDirectory(baseDirectory: URL, paneKey: String) -> URL {
        baseDirectory.appendingPathComponent(paneKey, isDirectory: true)
    }

    public static func snapshotFileURL(baseDirectory: URL, paneKey: String) -> URL {
        paneDirectory(baseDirectory: baseDirectory, paneKey: paneKey)
            .appendingPathComponent(fileBasename, isDirectory: false)
    }

    public static func accountsDirectory(baseDirectory: URL) -> URL {
        baseDirectory.appendingPathComponent(accountsDirectoryName, isDirectory: true)
    }

    public static func accountSnapshotFileURL(baseDirectory: URL, agent: String) -> URL {
        accountsDirectory(baseDirectory: baseDirectory)
            .appendingPathComponent("\(agent).json", isDirectory: false)
    }

    /// Reads an existing account-level snapshot from disk without staleness filtering.
    public static func readAccountRaw(agent: String, baseDirectory: URL) -> AgentStatuslineSnapshot? {
        guard let normalized = AgentStatuslineSnapshot.normalizedAccountAgent(agent) else { return nil }
        let url = accountSnapshotFileURL(baseDirectory: baseDirectory, agent: normalized)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AgentStatuslineSnapshot.self, from: data)
    }

    /// Atomically persists an account-level quota snapshot under `<baseDirectory>/accounts/<agent>.json`
    /// when `snapshot` carries quota windows for Claude Code or Antigravity. Never overwrites an
    /// existing account snapshot with a startup payload that lacks quota windows.
    @discardableResult
    public static func writeAccountIfChanged(
        _ snapshot: AgentStatuslineSnapshot,
        baseDirectory: URL,
        dedupeMs: Int64 = AgentStatuslineSnapshot.writeDedupeMs
    ) throws -> Bool {
        guard let agent = AgentStatuslineSnapshot.normalizedAccountAgent(snapshot.agent),
              snapshot.hasQuota else {
            return false
        }
        let accountSnap = snapshot.forAccountStore()
        if let existing = readAccountRaw(agent: agent, baseDirectory: baseDirectory),
           accountSnap.isAccountQuotaDuplicateOf(existing, dedupeMs: dedupeMs) {
            return false
        }
        try writeAccountAtomic(accountSnap, agent: agent, baseDirectory: baseDirectory)
        return true
    }

    public static func writeAccountAtomic(
        _ snapshot: AgentStatuslineSnapshot,
        agent: String,
        baseDirectory: URL
    ) throws {
        let dir = accountsDirectory(baseDirectory: baseDirectory)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(dir.path, 0o700)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(snapshot)

        let finalURL = accountSnapshotFileURL(baseDirectory: baseDirectory, agent: agent)
        let tmpName = ".\(agent).json.tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName, isDirectory: false)

        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var writeSucceeded = false
        defer {
            _ = Darwin.close(fd)
            if !writeSucceeded {
                _ = Darwin.unlink(tmpURL.path)
            }
        }
        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fchmod(fd, 0o600)
        guard Darwin.rename(tmpURL.path, finalURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        writeSucceeded = true
    }

    /// Reads an existing snapshot from disk without staleness filtering (used by dedupe writer).
    public static func readRaw(paneKey: String, baseDirectory: URL) -> AgentStatuslineSnapshot? {
        let url = snapshotFileURL(baseDirectory: baseDirectory, paneKey: paneKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AgentStatuslineSnapshot.self, from: data)
    }

    /// Atomically persists `snapshot` under `<baseDirectory>/<paneKey>/latest.json` (dir 0700, file 0600),
    /// skipping redundant rewrites within `dedupeMs` when content is unchanged.
    @discardableResult
    public static func writeIfChanged(
        _ snapshot: AgentStatuslineSnapshot,
        paneKey: String,
        baseDirectory: URL,
        dedupeMs: Int64 = AgentStatuslineSnapshot.writeDedupeMs
    ) throws -> Bool {
        if let existing = readRaw(paneKey: paneKey, baseDirectory: baseDirectory),
           snapshot.isDuplicateOf(existing, dedupeMs: dedupeMs) {
            return false
        }
        try writeAtomic(snapshot, paneKey: paneKey, baseDirectory: baseDirectory)
        return true
    }

    public static func writeAtomic(
        _ snapshot: AgentStatuslineSnapshot,
        paneKey: String,
        baseDirectory: URL
    ) throws {
        let dir = paneDirectory(baseDirectory: baseDirectory, paneKey: paneKey)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(dir.path, 0o700)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(snapshot)

        let finalURL = dir.appendingPathComponent(fileBasename, isDirectory: false)
        let tmpName = ".\(fileBasename).tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName, isDirectory: false)

        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var writeSucceeded = false
        defer {
            _ = Darwin.close(fd)
            if !writeSucceeded {
                _ = Darwin.unlink(tmpURL.path)
            }
        }
        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fchmod(fd, 0o600)
        guard Darwin.rename(tmpURL.path, finalURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        writeSucceeded = true
    }

    /// Removes the pane's cached snapshot file (and optionally its enclosing pane directory).
    public static func remove(paneKey: String, baseDirectory: URL, removeDirectory: Bool = false) {
        if removeDirectory {
            let dir = paneDirectory(baseDirectory: baseDirectory, paneKey: paneKey)
            try? FileManager.default.removeItem(at: dir)
        } else {
            let file = snapshotFileURL(baseDirectory: baseDirectory, paneKey: paneKey)
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// Thread-safe `(ino, mtimeSec, mtimeNsec, size)` stat cache for reading local statusline snapshots
/// without re-parsing unchanged files on every Feishu sync tick.
public final class AgentStatuslineCache: Sendable {
    private struct FileFingerprint: Equatable {
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private struct CacheEntry {
        let fingerprint: FileFingerprint
        let snapshot: AgentStatuslineSnapshot?
    }

    private let storage = OSAllocatedUnfairLock(initialState: [String: CacheEntry]())

    public init() {}

    public func readFresh(
        paneKey: String,
        baseDirectory: URL,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded()),
        maxAgeMs: Int64 = AgentStatuslineSnapshot.staleTTLMs
    ) -> AgentStatuslineSnapshot? {
        let fileURL = AgentStatuslineStore.snapshotFileURL(baseDirectory: baseDirectory, paneKey: paneKey)
        let path = fileURL.path
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else {
            storage.withLock { _ = $0.removeValue(forKey: path) }
            return nil
        }
        let fingerprint = FileFingerprint(
            ino: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(st.st_size)
        )
        let cached: AgentStatuslineSnapshot?? = storage.withLock { dict in
            if let existing = dict[path], existing.fingerprint == fingerprint {
                return existing.snapshot
            }
            return nil
        }
        let rawSnapshot: AgentStatuslineSnapshot?
        if let hit = cached {
            rawSnapshot = hit
        } else {
            let decoded: AgentStatuslineSnapshot?
            if let data = try? Data(contentsOf: fileURL) {
                decoded = try? JSONDecoder().decode(AgentStatuslineSnapshot.self, from: data)
            } else {
                decoded = nil
            }
            storage.withLock { dict in
                dict[path] = CacheEntry(fingerprint: fingerprint, snapshot: decoded)
            }
            rawSnapshot = decoded
        }
        guard let snapshot = rawSnapshot else { return nil }
        guard snapshot.timestampMs >= nowMs - maxAgeMs else { return nil }
        return snapshot.pruningExpiredWindows(nowMs: nowMs)
    }

    public func invalidate(paneKey: String, baseDirectory: URL) {
        let path = AgentStatuslineStore.snapshotFileURL(baseDirectory: baseDirectory, paneKey: paneKey).path
        storage.withLock { _ = $0.removeValue(forKey: path) }
    }

    public func clear() {
        storage.withLock { $0.removeAll() }
    }
}
