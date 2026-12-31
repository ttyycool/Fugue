import Foundation

extension DeckServerFeatureName {
    /// Local-only account quota RPC (`agent.quota`) and push event (`agent.quota_changed`).
    public static let agentQuota = "agent_quota.v1"
}

extension DeckAgentPreset {
    /// Only Codex, Claude Code and Antigravity (`agy`) provide reliable local account quota data
    /// without network calls. Unsupported agents never render any quota UI elements.
    public var supportsAccountQuota: Bool {
        switch self {
        case .codex, .claude, .agy: return true
        case .trae, .cursor: return false
        }
    }
}

// MARK: - Protocol DTOs (matching fugue-protocol/src/quota.rs)

public struct DeckQuotaWindowSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var window_minutes: Int
    public var used_percent: Double
    public var resets_at_ms: Int64?
    public var reset_relative: Bool

    public init(
        id: String,
        window_minutes: Int,
        used_percent: Double,
        resets_at_ms: Int64? = nil,
        reset_relative: Bool = false
    ) {
        self.id = id
        self.window_minutes = window_minutes
        self.used_percent = used_percent
        self.resets_at_ms = resets_at_ms
        self.reset_relative = reset_relative
    }

    private enum CodingKeys: String, CodingKey {
        case id, window_minutes, used_percent, resets_at_ms, reset_relative
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        window_minutes = try c.decode(Int.self, forKey: .window_minutes)
        used_percent = try c.decode(Double.self, forKey: .used_percent)
        resets_at_ms = try c.decodeIfPresent(Int64.self, forKey: .resets_at_ms)
        reset_relative = try c.decodeIfPresent(Bool.self, forKey: .reset_relative) ?? false
    }

    public var clampedPercent: Double {
        min(100.0, max(0.0, used_percent.isFinite ? used_percent : 0.0))
    }

    public var roundedPercent: Int {
        Int(clampedPercent.rounded())
    }

    /// True when the window has passed its reset deadline at `nowMs`. Relative windows active when
    /// recorded get `relativeGraceMs` (30 s, matching statusline dedupe) before expiring.
    public func isExpired(at nowMs: Int64, recordedAtMs: Int64, relativeGraceMs: Int64 = 30_000) -> Bool {
        guard let resetsAt = resets_at_ms, resetsAt > 0 else { return false }
        let effectiveNow = max(nowMs, recordedAtMs)
        let grace: Int64 = (reset_relative && resetsAt > recordedAtMs) ? max(0, relativeGraceMs) : 0
        return resetsAt <= effectiveNow - grace
    }
}

public struct DeckQuotaCreditsSnapshot: Codable, Equatable, Sendable {
    public var has_credits: Bool
    public var unlimited: Bool
    public var balance: String?

    public init(has_credits: Bool = false, unlimited: Bool = false, balance: String? = nil) {
        self.has_credits = has_credits
        self.unlimited = unlimited
        self.balance = balance
    }

    private enum CodingKeys: String, CodingKey {
        case has_credits, unlimited, balance
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        has_credits = try c.decodeIfPresent(Bool.self, forKey: .has_credits) ?? false
        unlimited = try c.decodeIfPresent(Bool.self, forKey: .unlimited) ?? false
        balance = try c.decodeIfPresent(String.self, forKey: .balance)
    }
}

public struct DeckAgentQuotaSnapshot: Codable, Equatable, Sendable {
    public var agent: String
    public var source: String
    public var updated_at_ms: Int64
    public var windows: [DeckQuotaWindowSnapshot]
    public var buckets: [String: DeckQuotaWindowSnapshot]
    public var plan_type: String?
    public var credits: DeckQuotaCreditsSnapshot?
    public var model: String?
    public var model_display_name: String?
    /// Why there is no quota (`DeckQuotaDimReason.init(unavailable:)`): no window and no bucket then.
    public var unavailable: String?

    public init(
        agent: String,
        source: String,
        updated_at_ms: Int64,
        windows: [DeckQuotaWindowSnapshot] = [],
        buckets: [String: DeckQuotaWindowSnapshot] = [:],
        plan_type: String? = nil,
        credits: DeckQuotaCreditsSnapshot? = nil,
        model: String? = nil,
        model_display_name: String? = nil,
        unavailable: String? = nil
    ) {
        self.agent = agent
        self.source = source
        self.updated_at_ms = updated_at_ms
        self.windows = windows
        self.buckets = buckets
        self.plan_type = plan_type
        self.credits = credits
        self.model = model
        self.model_display_name = model_display_name
        self.unavailable = unavailable
    }

    private enum CodingKeys: String, CodingKey {
        case agent, source, updated_at_ms, windows, buckets, plan_type, credits, model, model_display_name, unavailable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(String.self, forKey: .agent)
        source = try c.decode(String.self, forKey: .source)
        updated_at_ms = try c.decode(Int64.self, forKey: .updated_at_ms)
        windows = try c.decodeIfPresent([DeckQuotaWindowSnapshot].self, forKey: .windows) ?? []
        buckets = try c.decodeIfPresent([String: DeckQuotaWindowSnapshot].self, forKey: .buckets) ?? [:]
        plan_type = try c.decodeIfPresent(String.self, forKey: .plan_type)
        credits = try c.decodeIfPresent(DeckQuotaCreditsSnapshot.self, forKey: .credits)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        model_display_name = try c.decodeIfPresent(String.self, forKey: .model_display_name)
        unavailable = try c.decodeIfPresent(String.self, forKey: .unavailable)
    }

    /// Parses a passive Codex `account/rateLimits/updated` notification (camelCase or snake_case).
    /// Used when Deck talks directly to a local `codex app-server`; never sends `account/rateLimits/read`.
    public static func parseCodexRateLimitsNotification(
        params: [String: Any],
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> DeckAgentQuotaSnapshot? {
        let limits: [String: Any]
        if let direct = (params["rateLimits"] as? [String: Any]) ?? (params["rate_limits"] as? [String: Any]) {
            limits = direct
        } else if let byID = (params["rateLimitsByLimitId"] as? [String: Any]) ?? (params["rate_limits_by_limit_id"] as? [String: Any]),
                  let chosen = (byID["codex"] as? [String: Any]) ?? byID.values.compactMap({ $0 as? [String: Any] }).first {
            limits = chosen
        } else {
            limits = params
        }

        func finiteDouble(_ value: Any?) -> Double? {
            guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }

        func parseResetsMs(_ value: Any?) -> Int64? {
            if let d = finiteDouble(value), d > 0 {
                let ms = d < 1e12 ? (d * 1000.0).rounded() : d.rounded()
                guard ms.isFinite, ms > 0, ms < Double(Int64.max) else { return nil }
                return Int64(ms)
            }
            if let str = value as? String, str.contains("T") {
                let frac = ISO8601DateFormatter()
                frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = frac.date(from: str), date.timeIntervalSince1970 > 0 {
                    return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
                }
                let std = ISO8601DateFormatter()
                std.formatOptions = [.withInternetDateTime]
                if let date = std.date(from: str), date.timeIntervalSince1970 > 0 {
                    return Int64((date.timeIntervalSince1970 * 1000.0).rounded())
                }
            }
            return nil
        }

        func parseWindow(id: String, raw: Any?) -> DeckQuotaWindowSnapshot? {
            guard let obj = raw as? [String: Any] else { return nil }
            guard let used = finiteDouble(obj["usedPercent"] ?? obj["used_percent"]) else { return nil }
            guard let minsDouble = finiteDouble(obj["windowDurationMins"] ?? obj["window_minutes"] ?? obj["windowMinutes"]) else {
                return nil
            }
            let mins = Int(minsDouble.rounded())
            guard mins > 0 else { return nil }
            let resets = parseResetsMs(obj["resetsAt"] ?? obj["resets_at"])
            return DeckQuotaWindowSnapshot(
                id: id,
                window_minutes: mins,
                used_percent: min(100.0, max(0.0, used)),
                resets_at_ms: resets,
                reset_relative: false
            )
        }

        let windows = [
            parseWindow(id: "primary", raw: limits["primary"]),
            parseWindow(id: "secondary", raw: limits["secondary"]),
        ].compactMap { $0 }
        guard !windows.isEmpty else { return nil }

        let planType = ((limits["planType"] as? String) ?? (limits["plan_type"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var credits: DeckQuotaCreditsSnapshot?
        if let credObj = limits["credits"] as? [String: Any] {
            let has = (credObj["hasCredits"] as? Bool) ?? (credObj["has_credits"] as? Bool) ?? false
            let unlimited = (credObj["unlimited"] as? Bool) ?? false
            let bal: String?
            if let s = credObj["balance"] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bal = s.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let n = finiteDouble(credObj["balance"]) {
                bal = String(n)
            } else {
                bal = nil
            }
            credits = DeckQuotaCreditsSnapshot(has_credits: has, unlimited: unlimited, balance: bal)
        }

        return DeckAgentQuotaSnapshot(
            agent: "codex",
            source: "codex_app_server",
            updated_at_ms: nowMs,
            windows: windows,
            buckets: [:],
            plan_type: (planType?.isEmpty == false) ? planType : nil,
            credits: credits
        )
    }
}

public struct DeckAgentQuotaResponse: Decodable, Equatable, Sendable {
    public var supported_agents: [String]
    public var quotas: [String: DeckAgentQuotaSnapshot]

    public init(supported_agents: [String] = ["codex", "claude", "agy"], quotas: [String: DeckAgentQuotaSnapshot] = [:]) {
        self.supported_agents = supported_agents
        self.quotas = quotas
    }
}

public struct DeckAgentQuotaChangedEvent: Decodable, Equatable, Sendable {
    public var agent: String
    public var quota: DeckAgentQuotaSnapshot
}

// MARK: - Dynamic Formatting, Antigravity Bucket Routing & Dimmed Rules

public struct DeckQuotaResolvedWindow: Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var windowMinutes: Int
    public var usedPercent: Double
    public var roundedPercent: Int
    public var resetsAtMs: Int64?
    public var isExpired: Bool

    public init(
        id: String,
        label: String,
        windowMinutes: Int,
        usedPercent: Double,
        roundedPercent: Int,
        resetsAtMs: Int64?,
        isExpired: Bool
    ) {
        self.id = id
        self.label = label
        self.windowMinutes = windowMinutes
        self.usedPercent = usedPercent
        self.roundedPercent = roundedPercent
        self.resetsAtMs = resetsAtMs
        self.isExpired = isExpired
    }

    public func resetCountdownText(nowMs: Int64) -> String? {
        guard !isExpired, let resetsAtMs, resetsAtMs > nowMs else { return nil }
        return DeckQuotaFormatting.countdown(remainingSeconds: Double(resetsAtMs - nowMs) / 1000.0)
    }
}

public enum DeckQuotaDimReason: Equatable, Sendable {
    /// The server does not say why (an older one).
    case noSnapshot
    /// Fugue does not read the agent's status line, the only place it tells its quota.
    case notConnected
    /// The login in use has no plan with a quota.
    case noPlan
    /// The agent tells it with its next answer.
    case noReading
    case allExpired(updatedAtMs: Int64)
    case modelBucketUnavailable(modelLabel: String?, updatedAtMs: Int64)
    case serverUnsupported

    /// `fugue-protocol/src/quota.rs`, `QUOTA_*`.
    init?(unavailable: String?) {
        switch unavailable {
        case "not_connected": self = .notConnected
        case "no_plan": self = .noPlan
        case "no_reading": self = .noReading
        default: return nil
        }
    }
}

public enum DeckQuotaDisplayState: Equatable, Sendable {
    /// Agent has no local account quota (TRAE, Cursor): render nothing.
    case unsupported
    /// Supported agent (Codex / Claude Code / Antigravity) without fresh valid numbers: render dimmed.
    case dimmed(agent: DeckAgentPreset, reason: DeckQuotaDimReason)
    /// Supported agent with at least one valid (non-expired) window.
    case active(
        agent: DeckAgentPreset,
        windows: [DeckQuotaResolvedWindow],
        bucketLabel: String?,
        updatedAtMs: Int64,
        planType: String?,
        credits: DeckQuotaCreditsSnapshot?
    )

    public var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    public var isDimmed: Bool {
        if case .dimmed = self { return true }
        return false
    }

    /// Most constrained non-expired window (highest `usedPercent`, tie-break by shorter `windowMinutes`).
    public var tightestActiveWindow: DeckQuotaResolvedWindow? {
        guard case .active(_, let windows, _, _, _, _) = self else { return nil }
        return windows
            .filter { !$0.isExpired }
            .max { lhs, rhs in
                if lhs.usedPercent != rhs.usedPercent { return lhs.usedPercent < rhs.usedPercent }
                return lhs.windowMinutes > rhs.windowMinutes
            }
    }

    /// Highest used percentage among active windows (nil when dimmed or unsupported).
    public var maxActivePercent: Double? {
        tightestActiveWindow?.usedPercent
    }

    /// Compact multi-window pill text beside the composer context meter (e.g. `5h 18% · 7d 14%`,
    /// or `7d 3%` when the account only reports a weekly window). Expired windows in a partially
    /// active snapshot show `已重置` instead of a stale percentage.
    public var composerActiveLabel: String? {
        guard case .active(_, let windows, _, _, _, _) = self, !windows.isEmpty else { return nil }
        return windows
            .map { $0.isExpired ? "\($0.label) 已重置" : "\($0.label) \($0.roundedPercent)%" }
            .joined(separator: " · ")
    }

    /// Accessibility label for the composer quota badge across active and dimmed states.
    public var composerAccessibilityLabel: String? {
        switch self {
        case .unsupported:
            return nil
        case .dimmed(let agent, _):
            return "\(agent.shortName) \(composerDimLabel ?? "额度 --")"
        case .active(let agent, let windows, _, _, _, _):
            guard !windows.isEmpty else { return nil }
            let parts = windows.map {
                $0.isExpired ? "\($0.label) 已重置" : "\($0.label) 已用 \($0.roundedPercent)%"
            }
            return "\(agent.shortName) 账号额度 \(parts.joined(separator: "，"))"
        }
    }

    /// Short dimmed pill text beside the composer context meter (never shows a fake `0%`).
    public var composerDimLabel: String? {
        guard case .dimmed(_, let reason) = self else { return nil }
        switch reason {
        case .noSnapshot, .notConnected, .noPlan, .noReading: return "额度 --"
        case .allExpired: return "已重置"
        case .modelBucketUnavailable: return "额度 --"
        case .serverUnsupported: return "额度 --"
        }
    }

    /// Short dimmed guidance inside the model picker.
    public var pickerDimMessage: String? {
        guard case .dimmed(_, let reason) = self else { return nil }
        switch reason {
        case .noSnapshot, .noReading:
            return "暂无数据 · 下次对话后更新"
        case .notConnected:
            return "未接上状态栏 · 见 设置 › 集成"
        case .noPlan:
            return "当前登录方式没有套餐额度"
        case .allExpired:
            return "已重置 · 下次对话后更新"
        case .modelBucketUnavailable:
            return "暂无该模型桶 · 对话后更新"
        case .serverUnsupported:
            return "需更新 fugue-server"
        }
    }

    /// Full multi-line hover tooltip (used by both the composer badge and the model picker footer).
    public func tooltipText(nowMs: Int64) -> String {
        switch self {
        case .unsupported:
            return ""
        case .dimmed(let agent, let reason):
            switch reason {
            case .noSnapshot:
                let extra = (agent == .claude || agent == .agy) ? "（需启用 Fugue statusLine 旁路）" : ""
                return "\(agent.shortName) 账号额度\n暂未读取到本地快照，下次对话后更新\(extra)"
            case .notConnected:
                return "\(agent.shortName) 账号额度\n没有数据：Fugue 没有接上它的状态栏，读不到额度\n到 设置 › 集成 打开“与可用智能体集成”；已经打开的，点“更新集成”"
            case .noPlan:
                return "\(agent.shortName) 账号额度\n没有数据：当前登录方式没有套餐额度（例如 API key）"
            case .noReading:
                return "\(agent.shortName) 账号额度\n没有数据：还没有对话，下次对话后更新"
            case .allExpired(let updatedAtMs):
                let ago = DeckQuotaFormatting.updatedAgo(updatedAtMs: updatedAtMs, nowMs: nowMs)
                return "\(agent.shortName) 账号额度\n上次窗口已过重置时间，旧数值已失效；下次对话后更新\n\(ago)"
            case .modelBucketUnavailable(let modelLabel, let updatedAtMs):
                let scope = modelLabel.map { "（\($0)）" } ?? ""
                let ago = DeckQuotaFormatting.updatedAgo(updatedAtMs: updatedAtMs, nowMs: nowMs)
                return "\(agent.shortName) 账号额度\(scope)\n当前模型暂无对应额度桶快照，使用该模型对话后更新\n\(ago)"
            case .serverUnsupported:
                return "\(agent.shortName) 账号额度\n当前主机的 fugue-server 版本暂不支持本地额度同步"
            }
        case .active(let agent, let windows, let bucketLabel, let updatedAtMs, let planType, let credits):
            var header = "\(agent.shortName) 账号额度"
            if let bucketLabel, !bucketLabel.isEmpty {
                header += " · \(bucketLabel)"
            } else if let planLabel = DeckQuotaFormatting.planDisplayLabel(planType) {
                header += " · \(planLabel)"
            }
            var lines = [header]
            for w in windows {
                if w.isExpired {
                    lines.append("\(w.label)：已重置（下次对话后更新）")
                } else if let reset = w.resetCountdownText(nowMs: nowMs) {
                    lines.append("\(w.label)：已用 \(w.roundedPercent)% · \(reset) 后重置")
                } else if w.resetsAtMs != nil {
                    lines.append("\(w.label)：已用 \(w.roundedPercent)% · 即将重置")
                } else {
                    lines.append("\(w.label)：已用 \(w.roundedPercent)% · 重置时间未知")
                }
            }
            if let credits {
                if credits.unlimited {
                    lines.append("Credits：无限制")
                } else if credits.has_credits, let balance = credits.balance, !balance.isEmpty, balance != "0" {
                    lines.append("Credits 余额：\(balance)")
                }
            }
            lines.append(DeckQuotaFormatting.updatedAgo(updatedAtMs: updatedAtMs, nowMs: nowMs))
            return lines.joined(separator: "\n")
        }
    }

    /// Compact single-line summary for the provider rail icon tooltip.
    public func railSummary(nowMs: Int64) -> String? {
        switch self {
        case .unsupported:
            return nil
        case .dimmed(_, let reason):
            switch reason {
            case .allExpired: return "额度已重置（下次对话后更新）"
            case .noSnapshot, .noReading, .modelBucketUnavailable: return "额度待下次对话后更新"
            case .notConnected: return "额度未接上（见 设置 › 集成）"
            case .noPlan: return "当前登录方式没有套餐额度"
            case .serverUnsupported: return nil
            }
        case .active(_, let windows, let bucketLabel, _, _, _):
            let parts = windows.map { w -> String in
                w.isExpired ? "\(w.label) 已重置" : "\(w.label) \(w.roundedPercent)%"
            }
            guard !parts.isEmpty else { return nil }
            let joined = parts.joined(separator: " · ")
            if let bucketLabel, !bucketLabel.isEmpty {
                return "\(bucketLabel)：\(joined)"
            }
            return joined
        }
    }
}

public enum DeckQuotaFormatting {
    /// Dynamically derives a concise window name from `windowMinutes` (`300` -> `5h`, `10080` -> `7d`,
    /// `1440` -> `1d`, `90` -> `90m`). Never assumes `primary` is 5 hours.
    public static func windowName(minutes: Int) -> String {
        if minutes > 0 && minutes % 1440 == 0 {
            return "\(minutes / 1440)d"
        }
        if minutes > 0 && minutes % 60 == 0 {
            return "\(minutes / 60)h"
        }
        return "\(max(1, minutes))m"
    }

    /// Formats remaining time until reset (`2d4h`, `3h25m`, `12m`, `<1m`).
    public static func countdown(remainingSeconds: Double) -> String {
        guard remainingSeconds.isFinite, remainingSeconds > 0 else { return "<1m" }
        let total = Int(remainingSeconds)
        if total < 60 { return "<1m" }
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let mins = (total % 3_600) / 60
        if days > 0 {
            return hours > 0 ? "\(days)d\(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return mins > 0 ? "\(hours)h\(mins)m" : "\(hours)h"
        }
        return "\(max(1, mins))m"
    }

    /// Formats snapshot age ("刚刚更新", "更新于 5 分钟前", "更新于 2 小时前", "更新于 1 天前").
    public static func updatedAgo(updatedAtMs: Int64, nowMs: Int64) -> String {
        let elapsedSec = max(0, (nowMs - updatedAtMs) / 1000)
        if elapsedSec < 60 { return "刚刚更新" }
        if elapsedSec < 3_600 { return "更新于 \(elapsedSec / 60) 分钟前" }
        if elapsedSec < 86_400 { return "更新于 \(elapsedSec / 3_600) 小时前" }
        return "更新于 \(elapsedSec / 86_400) 天前"
    }

    public static func planDisplayLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "promax": return "ProMax"
        case "pro": return "Pro"
        case "plus": return "Plus"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        default: return trimmed
        }
    }
}

public enum DeckQuotaResolver {
    private static let geminiCodenameVariants = ["argon", "neon", "helium", "hydrogen", "carbon"]
    private static let geminiTierVariants = ["flash", "pro"]
    private static let effortSuffixTokens: Set<String> = ["low", "medium", "high", "xhigh", "max", "thinking"]
    private static let fiveHourTokens: Set<String> = ["5h", "fivehour", "five-hour", "five_hour"]
    private static let weeklyTokens: Set<String> = ["weekly", "7d", "sevenday", "seven-day", "seven_day"]

    private enum WindowKind {
        case fiveHour
        case weekly
    }

    public static func resolve(
        agent: DeckAgentPreset,
        snapshot: DeckAgentQuotaSnapshot?,
        serverSupportsQuota: Bool,
        modelHint: String? = nil,
        nowMs: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    ) -> DeckQuotaDisplayState {
        guard agent.supportsAccountQuota else { return .unsupported }
        guard let snapshot else {
            return .dimmed(agent: agent, reason: serverSupportsQuota ? .noSnapshot : .serverUnsupported)
        }
        if snapshot.windows.isEmpty, snapshot.buckets.isEmpty, let reason = DeckQuotaDimReason(unavailable: snapshot.unavailable) {
            return .dimmed(agent: agent, reason: reason)
        }

        let rawWindows: [DeckQuotaWindowSnapshot]
        let bucketLabel: String?

        if agent == .agy {
            let effectiveHint = effectiveAntigravityModelHint(preferred: modelHint, snapshot: snapshot)
            if !snapshot.buckets.isEmpty {
                let routed = routeAntigravityBuckets(
                    snapshot.buckets,
                    modelHint: effectiveHint,
                    recordedAtMs: snapshot.updated_at_ms,
                    nowMs: nowMs
                )
                rawWindows = routed.windows
                bucketLabel = routed.bucketLabel
                if rawWindows.isEmpty {
                    return .dimmed(
                        agent: agent,
                        reason: .modelBucketUnavailable(modelLabel: routed.bucketLabel, updatedAtMs: snapshot.updated_at_ms)
                    )
                }
            } else {
                // Legacy single-bucket Antigravity snapshot (no `buckets` map): only show when
                // compatible with the selected model.
                let hint = modelHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !isUnspecifiedModelHint(hint),
                   !isAntigravityModelCompatible(
                       snapshotModel: snapshot.model,
                       snapshotDisplayName: snapshot.model_display_name,
                       expected: hint
                   ) {
                    return .dimmed(
                        agent: agent,
                        reason: .modelBucketUnavailable(modelLabel: antigravityScopeLabel(forModelHint: hint), updatedAtMs: snapshot.updated_at_ms)
                    )
                }
                rawWindows = snapshot.windows
                bucketLabel = antigravityScopeLabel(forModelHint: effectiveHint)
            }
        } else {
            rawWindows = snapshot.windows
            bucketLabel = nil
        }

        let valid = rawWindows.filter { $0.window_minutes > 0 }
        guard !valid.isEmpty else {
            return .dimmed(agent: agent, reason: .noSnapshot)
        }

        let resolved: [DeckQuotaResolvedWindow] = valid
            .sorted {
                if $0.window_minutes != $1.window_minutes { return $0.window_minutes < $1.window_minutes }
                return $0.id < $1.id
            }
            .map { w in
                DeckQuotaResolvedWindow(
                    id: w.id,
                    label: DeckQuotaFormatting.windowName(minutes: w.window_minutes),
                    windowMinutes: w.window_minutes,
                    usedPercent: w.clampedPercent,
                    roundedPercent: w.roundedPercent,
                    resetsAtMs: w.resets_at_ms,
                    isExpired: w.isExpired(at: nowMs, recordedAtMs: snapshot.updated_at_ms)
                )
            }

        if resolved.allSatisfy(\.isExpired) {
            return .dimmed(agent: agent, reason: .allExpired(updatedAtMs: snapshot.updated_at_ms))
        }

        return .active(
            agent: agent,
            windows: resolved,
            bucketLabel: bucketLabel,
            updatedAtMs: snapshot.updated_at_ms,
            planType: snapshot.plan_type,
            credits: snapshot.credits
        )
    }

    // MARK: - Antigravity Multi-Bucket Routing

    private static func isUnspecifiedModelHint(_ trimmed: String) -> Bool {
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        return lower == "default" || lower == "auto"
    }

    private static func effectiveAntigravityModelHint(preferred: String?, snapshot: DeckAgentQuotaSnapshot) -> String {
        let trimmed = preferred?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !isUnspecifiedModelHint(trimmed) { return trimmed }
        return [snapshot.model, snapshot.model_display_name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !isUnspecifiedModelHint($0) }
            .joined(separator: " ")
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
        key.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
    }

    private static func hasAdjacent(_ tokens: [String], _ first: String, _ second: String) -> Bool {
        guard tokens.count >= 2 else { return false }
        for i in 0..<(tokens.count - 1) where tokens[i] == first && tokens[i + 1] == second {
            return true
        }
        return false
    }

    private static func matchesWindowKey(_ key: String, windowMinutes: Int, kind: WindowKind) -> Bool {
        let segs = keySegments(key)
        switch kind {
        case .fiveHour:
            if segs.contains("5h") || segs.contains("fivehour") || hasAdjacent(segs, "five", "hour") {
                return true
            }
            return windowMinutes > 0 && windowMinutes <= 1440
        case .weekly:
            if segs.contains("weekly") || segs.contains("7d") || segs.contains("sevenday") || hasAdjacent(segs, "seven", "day") {
                return true
            }
            return windowMinutes > 1440
        }
    }

    private static func isGenericWindowKey(_ key: String, kind: WindowKind) -> Bool {
        let low = key.lowercased()
        return kind == .fiveHour ? fiveHourTokens.contains(low) : weeklyTokens.contains(low)
    }

    private static func isCanonicalFamilyWindowKey(_ key: String, families: [String], kind: WindowKind) -> Bool {
        let low = key.lowercased()
        let suffixes = kind == .fiveHour ? fiveHourTokens : weeklyTokens
        for family in families {
            for sep in ["-", "_"] {
                let prefix = family + sep
                if low.hasPrefix(prefix) {
                    let rest = String(low.dropFirst(prefix.count))
                    if suffixes.contains(rest) { return true }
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

    public static func isAntigravityModelCompatible(
        snapshotModel: String?,
        snapshotDisplayName: String?,
        expected: String
    ) -> Bool {
        let trimmedExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isUnspecifiedModelHint(trimmedExpected) else { return true }
        let candidates = [snapshotModel, snapshotDisplayName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !isUnspecifiedModelHint($0) }
        guard !candidates.isEmpty else { return true }
        let expectedNorm = normalizeAntigravityModelKey(trimmedExpected)
        let expectedScope = antigravityScopeLabel(forModelHint: trimmedExpected)
        for cand in candidates {
            if cand.caseInsensitiveCompare(trimmedExpected) == .orderedSame { return true }
            let candNorm = normalizeAntigravityModelKey(cand)
            if !candNorm.isEmpty && candNorm == expectedNorm { return true }
            if let expectedScope,
               let candScope = antigravityScopeLabel(forModelHint: cand),
               candScope == expectedScope {
                return true
            }
        }
        return false
    }

    /// Human-readable short bucket scope label for display in the model picker & tooltip.
    public static func antigravityScopeLabel(forModelHint hint: String) -> String? {
        let tokens = alphanumericTokens(hint)
        let set = Set(tokens)
        guard !set.isEmpty else { return nil }
        let isClaude = !set.isDisjoint(with: ["claude", "opus", "sonnet", "haiku", "anthropic"])
        let isOpenAI = !set.isDisjoint(with: ["gpt", "openai"])
        if isClaude || isOpenAI {
            return "3P"
        }
        if set.contains("orchestrator"), (set.contains("g1pro") || hasAdjacent(tokens, "g1", "pro")) {
            return "Gemini Argon"
        }
        for codename in geminiCodenameVariants where set.contains(codename) {
            return "Gemini \(codename.capitalized)"
        }
        for tier in geminiTierVariants where set.contains(tier) {
            return "Gemini \(tier.capitalized)"
        }
        if set.contains("gemini") || set.contains("orchestrator") {
            return "Gemini"
        }
        return nil
    }

    private static func pickMostConstrained(
        _ candidates: [(key: String, window: DeckQuotaWindowSnapshot)],
        recordedAtMs: Int64,
        nowMs: Int64
    ) -> (key: String, window: DeckQuotaWindowSnapshot)? {
        candidates.sorted { lhs, rhs in
            let lhsActive = !lhs.window.isExpired(at: nowMs, recordedAtMs: recordedAtMs)
            let rhsActive = !rhs.window.isExpired(at: nowMs, recordedAtMs: recordedAtMs)
            if lhsActive != rhsActive { return lhsActive }
            if lhs.window.clampedPercent != rhs.window.clampedPercent {
                return lhs.window.clampedPercent > rhs.window.clampedPercent
            }
            return lhs.key < rhs.key
        }.first
    }

    private static func pickBucket(
        entries: [(key: String, window: DeckQuotaWindowSnapshot)],
        kind: WindowKind,
        modelHint: String,
        recordedAtMs: Int64,
        nowMs: Int64
    ) -> (key: String, window: DeckQuotaWindowSnapshot)? {
        let windowEntries = entries.filter { matchesWindowKey($0.key, windowMinutes: $0.window.window_minutes, kind: kind) }
        guard !windowEntries.isEmpty else { return nil }

        let hintTokens = alphanumericTokens(modelHint)
        let hintSet = Set(hintTokens)
        let isClaude = !hintSet.isDisjoint(with: ["claude", "opus", "sonnet", "haiku", "anthropic"])
        let isOpenAI = !hintSet.isDisjoint(with: ["gpt", "openai"])
        let isThirdParty = isClaude || isOpenAI
        let isGemini = !isThirdParty && (
            !hintSet.isDisjoint(with: ["gemini", "orchestrator"])
                || !hintSet.isDisjoint(with: geminiCodenameVariants)
        )
        let generic = windowEntries.filter { isGenericWindowKey($0.key, kind: kind) }

        if isThirdParty {
            if isClaude && !isOpenAI {
                let own = windowEntries.filter { isCanonicalFamilyWindowKey($0.key, families: ["claude", "anthropic"], kind: kind) }
                if !own.isEmpty { return pickMostConstrained(own, recordedAtMs: recordedAtMs, nowMs: nowMs) }
            } else if isOpenAI && !isClaude {
                let own = windowEntries.filter { isCanonicalFamilyWindowKey($0.key, families: ["gpt", "openai"], kind: kind) }
                if !own.isEmpty { return pickMostConstrained(own, recordedAtMs: recordedAtMs, nowMs: nowMs) }
            }
            let thirdParty = windowEntries.filter { isCanonicalFamilyWindowKey($0.key, families: ["3p"], kind: kind) }
            if !thirdParty.isEmpty { return pickMostConstrained(thirdParty, recordedAtMs: recordedAtMs, nowMs: nowMs) }
            return pickMostConstrained(generic, recordedAtMs: recordedAtMs, nowMs: nowMs)
        }

        if isGemini {
            var matchedCodenames = geminiCodenameVariants.filter { hintSet.contains($0) }
            if matchedCodenames.isEmpty,
               hintSet.contains("orchestrator"),
               (hintSet.contains("g1pro") || hasAdjacent(hintTokens, "g1", "pro")) {
                matchedCodenames.append("argon")
            }
            let variants = matchedCodenames.isEmpty
                ? geminiTierVariants.filter { hintSet.contains($0) }
                : matchedCodenames
            for variant in variants {
                let variantMatches = windowEntries.filter { entry in
                    (entry.key == "gemini" || entry.key.hasPrefix("gemini-") || entry.key.hasPrefix("gemini_"))
                        && keySegments(entry.key).contains(variant)
                }
                if !variantMatches.isEmpty {
                    return pickMostConstrained(variantMatches, recordedAtMs: recordedAtMs, nowMs: nowMs)
                }
            }
            let canonicalGemini = windowEntries.filter { isCanonicalFamilyWindowKey($0.key, families: ["gemini"], kind: kind) }
            if !canonicalGemini.isEmpty { return pickMostConstrained(canonicalGemini, recordedAtMs: recordedAtMs, nowMs: nowMs) }
            return pickMostConstrained(generic, recordedAtMs: recordedAtMs, nowMs: nowMs)
        }

        return pickMostConstrained(generic, recordedAtMs: recordedAtMs, nowMs: nowMs)
    }

    private static func routeAntigravityBuckets(
        _ buckets: [String: DeckQuotaWindowSnapshot],
        modelHint: String,
        recordedAtMs: Int64,
        nowMs: Int64
    ) -> (windows: [DeckQuotaWindowSnapshot], bucketLabel: String?) {
        let entries = buckets.map { (key: $0.key.lowercased(), window: $0.value) }
        let five = pickBucket(entries: entries, kind: .fiveHour, modelHint: modelHint, recordedAtMs: recordedAtMs, nowMs: nowMs)
        let weekly = pickBucket(entries: entries, kind: .weekly, modelHint: modelHint, recordedAtMs: recordedAtMs, nowMs: nowMs)
        let picked = [five, weekly].compactMap { $0 }
        let scope = antigravityScopeLabel(forModelHint: modelHint) ?? picked.first.flatMap { scopeLabelFromBucketKey($0.key) }
        return (picked.map(\.window), scope)
    }

    private static func scopeLabelFromBucketKey(_ key: String) -> String? {
        let segs = keySegments(key)
        if segs.contains("3p") { return "3P" }
        if segs.contains("claude") || segs.contains("anthropic") { return "Claude" }
        if segs.contains("gpt") || segs.contains("openai") { return "OpenAI" }
        for codename in geminiCodenameVariants where segs.contains(codename) {
            return "Gemini \(codename.capitalized)"
        }
        for tier in geminiTierVariants where segs.contains(tier) {
            return "Gemini \(tier.capitalized)"
        }
        if segs.contains("gemini") { return "Gemini" }
        return nil
    }
}
