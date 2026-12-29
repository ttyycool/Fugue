import Darwin
import Foundation
import FugueCodingAgents
import os

// MARK: - Card Footer Extension Config & Output Parser

struct FeishuCardFooterExtensionConfig: Equatable, Sendable {
    static let defaultRefreshSeconds = 60
    static let minRefreshSeconds = 10
    static let maxRefreshSeconds = 3_600
    static let maxCommandLength = 1_024
    static let maxSegments = 4
    static let maxSegmentChars = 40
    static let commandTimeoutSeconds: TimeInterval = 3.0
    static let maxOutputBytes = 16 * 1024
    static let staleTTLSeconds: TimeInterval = 600

    var command: String
    var refreshSeconds: Int

    init?(command rawCommand: String, refreshSeconds: Int = defaultRefreshSeconds) {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxCommandLength else { return nil }
        self.command = trimmed
        self.refreshSeconds = min(Self.maxRefreshSeconds, max(Self.minRefreshSeconds, refreshSeconds))
    }

    static func parseOutput(_ stdout: String) -> [String] {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var rawItems: [String]?
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let segments = json["segments"] as? [Any] {
            rawItems = segments.compactMap { $0 as? String }
        }
        let candidates = rawItems ?? trimmed.components(separatedBy: .newlines)

        var out: [String] = []
        for raw in candidates {
            if let cleaned = cleanSegment(raw) {
                out.append(cleaned)
                if out.count >= maxSegments { break }
            }
        }
        return out
    }

    private static func cleanSegment(_ raw: String) -> String? {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for s in raw.unicodeScalars {
            let v = s.value
            if v < 0x20 || v == 0x7F || v == 0x2028 || v == 0x2029 {
                scalars.append(UnicodeScalar(0x20)!)
            } else {
                scalars.append(s)
            }
        }
        let collapsed = String(String.UnicodeScalarView(scalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > maxSegmentChars {
            return String(collapsed.prefix(maxSegmentChars - 1)) + "…"
        }
        return collapsed
    }
}

struct FeishuCardFooterContext: Equatable, Sendable {
    var appID: String
    var agentName: String
    var workspaceName: String = ""
    var workingDirectory: String = ""
    var sessionID: String = ""
    var model: String = ""
    var contextPercent: Int? = nil
    var elapsedSeconds: TimeInterval? = nil

    var cacheKey: String {
        let app = appID.isEmpty ? "_default" : appID
        let agent = agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sid = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(app)|\(agent)|\(sid)"
    }

    var contextFingerprint: String {
        let pctStr = contextPercent.map(String.init) ?? ""
        let elapsedStr = formattedElapsedEnvValue ?? ""
        return "\(model)|\(pctStr)|\(elapsedStr)"
    }

    private var formattedElapsedEnvValue: String? {
        guard let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return nil }
        return String(format: "%.1f", elapsedSeconds)
    }

    func environmentOverrides() -> [String: String] {
        var env: [String: String] = [
            "FUGUE_FEISHU_APP_ID": appID,
            "FUGUE_FEISHU_AGENT": agentName,
            "BOTMUX_LARK_APP_ID": appID,
            "BOTMUX_CLI_ID": agentName.lowercased()
        ]
        if !workspaceName.isEmpty { env["FUGUE_FEISHU_WORKSPACE"] = workspaceName }
        if !workingDirectory.isEmpty { env["FUGUE_FEISHU_CWD"] = workingDirectory }
        if !sessionID.isEmpty { env["FUGUE_FEISHU_SESSION_ID"] = sessionID }
        if !model.isEmpty { env["FUGUE_FEISHU_MODEL"] = model }
        if let contextPercent { env["FUGUE_FEISHU_CTX_PCT"] = String(contextPercent) }
        if let elapsed = formattedElapsedEnvValue { env["FUGUE_FEISHU_ELAPSED_SEC"] = elapsed }
        return env
    }
}

// MARK: - Non-Blocking Shell Command Runner & Cache

enum FeishuCardFooterExtensionRunner {
    typealias Runner = @Sendable (_ command: String, _ envOverrides: [String: String]) async -> String?

    /// Executes `/bin/sh -c <command>` with stdin closed, bounded stdout (`16 KB`), and a strict 3s timeout.
    static func runCommand(
        _ command: String,
        environmentOverrides: [String: String] = [:],
        timeout: TimeInterval = FeishuCardFooterExtensionConfig.commandTimeoutSeconds
    ) async -> String? {
        let output = await FeishuAgentCLIRunner.runAsync(
            executable: "/bin/sh",
            arguments: ["-c", command],
            stdin: nil,
            environmentOverrides: environmentOverrides,
            timeout: timeout,
            acceptNonZeroExitWithOutput: false,
            acceptOutputOnTimeout: false
        )
        guard let output else { return nil }
        if output.utf8.count > FeishuCardFooterExtensionConfig.maxOutputBytes {
            return nil
        }
        return output
    }
}

/// Non-blocking cache for `cardFooterExtension` script output.
/// Reading never blocks Feishu card rendering; stale entries refresh asynchronously in the background
/// and expire silently after `staleTTLSeconds` if refreshes fail.
@MainActor
final class FeishuCardFooterExtensionCache {
    private struct Entry {
        var command: String
        var segments: [String]?
        var succeededAt: Date?
        var lastAttemptAt: Date?
        var lastContextFingerprint: String?
        var inFlight: Task<Void, Never>?
    }

    private var entries: [String: Entry] = [:]
    var runner: FeishuCardFooterExtensionRunner.Runner
    var now: () -> Date = Date.init
    var staleTTL: TimeInterval = FeishuCardFooterExtensionConfig.staleTTLSeconds
    var minContextChangeRefreshInterval: TimeInterval = 1.0

    init(runner: @escaping FeishuCardFooterExtensionRunner.Runner = { command, env in
        await FeishuCardFooterExtensionRunner.runCommand(command, environmentOverrides: env)
    }) {
        self.runner = runner
    }

    deinit {
        for entry in entries.values {
            entry.inFlight?.cancel()
        }
    }

    /// Returns currently cached segments immediately without waiting; schedules a background refresh when due.
    func cachedSegments(
        config: FeishuCardFooterExtensionConfig?,
        context: FeishuCardFooterContext,
        onRefreshed: (@MainActor () -> Void)? = nil
    ) -> [String] {
        let key = context.cacheKey
        guard let config else {
            if let existing = entries.removeValue(forKey: key) {
                existing.inFlight?.cancel()
            }
            return []
        }

        let current = now()
        if entries[key]?.command != config.command {
            entries[key]?.inFlight?.cancel()
            entries[key] = Entry(command: config.command)
        }

        let refreshInterval = TimeInterval(config.refreshSeconds)
        let fingerprint = context.contextFingerprint
        let shouldRefresh: Bool = {
            guard let entry = entries[key] else { return true }
            if entry.inFlight != nil { return false }
            guard let lastAttempt = entry.lastAttemptAt else { return true }
            let elapsed = current.timeIntervalSince(lastAttempt)
            if elapsed >= refreshInterval { return true }
            if entry.lastContextFingerprint != fingerprint && elapsed >= minContextChangeRefreshInterval {
                return true
            }
            return false
        }()

        if shouldRefresh {
            entries[key]?.lastAttemptAt = current
            entries[key]?.lastContextFingerprint = fingerprint
            let cmd = config.command
            let envOverrides = context.environmentOverrides()
            let activeRunner = runner
            let task = Task { @MainActor [weak self] in
                let rawOutput = await activeRunner(cmd, envOverrides)
                guard let self, self.entries[key]?.command == cmd else { return }
                self.entries[key]?.inFlight = nil
                if let rawOutput {
                    let parsed = FeishuCardFooterExtensionConfig.parseOutput(rawOutput)
                    let previous = self.entries[key]?.segments
                    self.entries[key]?.segments = parsed
                    self.entries[key]?.succeededAt = self.now()
                    if parsed != previous {
                        onRefreshed?()
                    }
                }
            }
            entries[key]?.inFlight = task
        }

        guard let entry = entries[key],
              let okAt = entry.succeededAt,
              current.timeIntervalSince(okAt) <= staleTTL,
              let segments = entry.segments else {
            return []
        }
        return segments
    }

    /// Executes the command immediately and updates the cache (used by Settings UI "Test" button and unit tests).
    @discardableResult
    func refreshNow(
        config: FeishuCardFooterExtensionConfig,
        context: FeishuCardFooterContext
    ) async -> [String]? {
        let key = context.cacheKey
        entries[key]?.inFlight?.cancel()
        entries[key] = Entry(
            command: config.command,
            lastAttemptAt: now(),
            lastContextFingerprint: context.contextFingerprint
        )
        let rawOutput = await runner(config.command, context.environmentOverrides())
        guard let rawOutput else { return nil }
        let parsed = FeishuCardFooterExtensionConfig.parseOutput(rawOutput)
        entries[key]?.segments = parsed
        entries[key]?.succeededAt = now()
        return parsed
    }

    func reset() {
        for entry in entries.values {
            entry.inFlight?.cancel()
        }
        entries.removeAll()
    }
}

// MARK: - Card Footer Formatter

enum FeishuCardFooterFormatter {
    /// Usage is always shown, and so is the reply time of a finished turn (`showReplyTiming`:
    /// the turn finished). Both were settings once (`showCardUsage`, `showReplyTiming`).
    static func buildFooter(
        usage: AgentUsageSnapshot?,
        elapsedSeconds: TimeInterval?,
        showReplyTiming: Bool,
        extensionSegments: [String],
        now: Date = Date()
    ) -> String? {
        var parts: [String] = []

        let lowerExtensions = extensionSegments.map { $0.lowercased() }
        let extensionHasContext = lowerExtensions.contains { $0.hasPrefix("ctx ") }

        if let usage {
            if let model = usage.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                parts.append(compactModelName(model))
            }
            if !extensionHasContext {
                if let pct = usage.contextPercent {
                    parts.append("ctx \(pct)%")
                } else if let input = usage.inputTokens, let output = usage.outputTokens, (input > 0 || output > 0) {
                    parts.append("in \(formatTokenCount(input)) · out \(formatTokenCount(output))")
                }
            }

            let activeWindows = usage.quotaWindows
                .filter { window in
                    if let resetsAt = window.resetsAt { return resetsAt > now }
                    return true
                }
                .sorted { $0.windowMinutes < $1.windowMinutes }
            for window in activeWindows {
                let winName = formatQuotaWindowName(minutes: window.windowMinutes)
                let lowerWin = winName.lowercased()
                if lowerExtensions.contains(where: { $0.hasPrefix(lowerWin + " ") || $0 == lowerWin }) {
                    continue
                }
                let pct = max(0, min(100, window.usedPercent))
                if let resetsAt = window.resetsAt {
                    let remaining = resetsAt.timeIntervalSince(now)
                    if remaining > 0 {
                        parts.append("\(winName) \(pct)% (\(formatCountdown(remaining)))")
                    } else {
                        parts.append("\(winName) \(pct)%")
                    }
                } else {
                    parts.append("\(winName) \(pct)%")
                }
            }
        }

        if showReplyTiming, let rawElapsed = elapsedSeconds ?? usage?.turnDurationSeconds, rawElapsed.isFinite, rawElapsed >= 0.1 {
            parts.append("⏱ \(formatElapsed(rawElapsed))")
        }

        for seg in extensionSegments where !seg.isEmpty {
            parts.append(seg)
        }

        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    static func compactModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip trailing 8-digit date suffix like -20251001 if present.
        if trimmed.count > 10 {
            let suffix = trimmed.suffix(9)
            if suffix.first == "-", suffix.dropFirst().allSatisfy(\.isNumber) {
                return String(trimmed.dropLast(9))
            }
        }
        return trimmed
    }

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            let k = Double(count) / 1_000.0
            return k >= 100 ? String(format: "%.0fk", k) : String(format: "%.1fk", k)
        }
        return "\(count)"
    }

    static func formatQuotaWindowName(minutes: Int) -> String {
        if minutes > 0 && minutes % 1440 == 0 {
            return "\(minutes / 1440)d"
        }
        if minutes > 0 && minutes % 60 == 0 {
            return "\(minutes / 60)h"
        }
        return "\(max(1, minutes))m"
    }

    static func formatCountdown(_ seconds: TimeInterval) -> String {
        let total = max(60, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let mins = (total % 3_600) / 60
        if days > 0 { return "\(days)d\(hours)h" }
        if hours > 0 { return "\(hours)h\(mins)m" }
        return "\(mins)m"
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        if seconds < 10 {
            return String(format: "%.1fs", seconds)
        }
        let whole = Int(seconds.rounded())
        if whole < 60 {
            return "\(whole)s"
        }
        let mins = whole / 60
        let rem = whole % 60
        if mins < 60 {
            return rem == 0 ? "\(mins)m" : "\(mins)m \(rem)s"
        }
        let hrs = mins / 60
        let remMins = mins % 60
        return remMins == 0 ? "\(hrs)h" : "\(hrs)h \(remMins)m"
    }
}
