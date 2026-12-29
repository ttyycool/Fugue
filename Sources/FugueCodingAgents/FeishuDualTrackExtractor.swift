import CryptoKit
import Foundation
import os

/// Snapshot of the terminal's visible viewport lines and cursor geometry used by Track B chrome cleaners.
public struct TerminalViewportCursorSnapshot: Equatable, Sendable {
    public var viewportLines: [String]
    public var cursorRow: Int
    public var cursorColumn: Int
    public var cursorVisible: Bool
    public var isScrolledToBottom: Bool

    public init(
        viewportLines: [String],
        cursorRow: Int,
        cursorColumn: Int,
        cursorVisible: Bool,
        isScrolledToBottom: Bool
    ) {
        self.viewportLines = viewportLines
        self.cursorRow = cursorRow
        self.cursorColumn = cursorColumn
        self.cursorVisible = cursorVisible
        self.isScrolledToBottom = isScrolledToBottom
    }
}

/// Optional localization bridge so `FugueCodingAgents` stays independent of UI bundles while
/// honoring the host app's active language when installed.
public enum AgentLocalization: Sendable {
    private static let translator = OSAllocatedUnfairLock<@Sendable (String) -> String>(initialState: { $0 })

    public static func setTranslator(_ block: @escaping @Sendable (String) -> String) {
        translator.withLock { $0 = block }
    }

    public static func string(_ english: String) -> String {
        let fn = translator.withLock { $0 }
        return fn(english)
    }
}

public enum FeishuAgentActivityState: String, Codable, Equatable, Sendable {
    case idle
    case working
    case blocked
    case done
    case error
    case exited

    public var textTagColor: String {
        switch self {
        case .working: return "blue"
        case .blocked: return "orange"
        case .done: return "green"
        case .error: return "red"
        case .idle, .exited: return "neutral"
        }
    }

    public var badgeEmoji: String {
        switch self {
        case .working: return "⚡"
        case .blocked: return "⏳"
        case .done: return "✅"
        case .error: return "⚠️"
        case .idle: return "💤"
        case .exited: return "⏹"
        }
    }

    public var label: String {
        switch self {
        case .working: return AgentLocalization.string("Working")
        case .blocked: return AgentLocalization.string("Waiting for you")
        case .done: return AgentLocalization.string("Done")
        case .error: return AgentLocalization.string("Failed")
        case .idle: return AgentLocalization.string("Idle")
        case .exited: return AgentLocalization.string("Exited")
        }
    }
}

public enum AgentTranscriptTurnState: String, Codable, Equatable, Sendable {
    case streaming
    case completed
    /// The record has no turn-end marker (agy, Cursor) and the turn is not visibly waiting on a tool:
    /// completion is left to the agent's Stop hook and the screen settling.
    case undetermined
}

public struct AgentInteractiveChoice: Equatable, Codable, Sendable {
    public var key: String
    public var label: String
    public var isPrimary: Bool
    public var isDanger: Bool

    public init(key: String, label: String, isPrimary: Bool, isDanger: Bool) {
        self.key = key
        self.label = label
        self.isPrimary = isPrimary
        self.isDanger = isDanger
    }
}

public typealias FeishuInteractiveChoice = AgentInteractiveChoice

public struct FeishuCardViewOptions: Equatable, Codable, Sendable {
    /// `nil` = smart auto (collapsed when structured Track A output exists and not blocked; expanded otherwise).
    public var viewportExpanded: Bool? = nil
    /// `false` = compact 16 lines, `true` = expanded 36 lines.
    public var viewportFullHeight: Bool = false
    /// `0` = pinned to live bottom; `> 0` = scrolled up by N lines in terminal scrollback.
    public var viewportScrollOffset: Int = 0
    /// Whether the 2-row TUI navigation & control keypad is explicitly expanded beneath the terminal viewport.
    public var showKeypad: Bool = false

    public init(
        viewportExpanded: Bool? = nil,
        viewportFullHeight: Bool = false,
        viewportScrollOffset: Int = 0,
        showKeypad: Bool = false
    ) {
        self.viewportExpanded = viewportExpanded
        self.viewportFullHeight = viewportFullHeight
        self.viewportScrollOffset = viewportScrollOffset
        self.showKeypad = showKeypad
    }

}

public struct AgentToolSummary: Equatable, Codable, Sendable {
    public var name: String
    public var detail: String

    public init(name: String, detail: String) {
        self.name = name
        self.detail = detail
    }

    public var icon: String {
        switch name.lowercased() {
        case "bash", "exec_command", "shell": return "💻"
        case "edit", "multi_edit", "apply_patch": return "✏️"
        case "write": return "📝"
        case "read", "grep", "glob": return "🔍"
        case "task", "agent", "subagent": return "🤖"
        default: return "🔧"
        }
    }

}

public typealias FeishuToolSummary = AgentToolSummary

public struct AgentQuotaWindow: Equatable, Codable, Sendable {
    public var windowMinutes: Int
    public var usedPercent: Int
    public var resetsAt: Date?

    public init(windowMinutes: Int, usedPercent: Int, resetsAt: Date? = nil) {
        self.windowMinutes = windowMinutes
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }
}

public struct AgentUsageSnapshot: Equatable, Codable, Sendable {
    public var model: String?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?
    public var cacheCreateTokens: Int?
    public var contextUsedTokens: Int?
    public var contextWindowTokens: Int?
    /// Authoritative context usage percentage reported directly by the agent (e.g. local statusLine snapshot).
    public var reportedContextPercent: Int? = nil
    public var quotaWindows: [AgentQuotaWindow] = []
    public var turnDurationSeconds: TimeInterval?

    public init(
        model: String? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cacheReadTokens: Int? = nil,
        cacheCreateTokens: Int? = nil,
        contextUsedTokens: Int? = nil,
        contextWindowTokens: Int? = nil,
        reportedContextPercent: Int? = nil,
        quotaWindows: [AgentQuotaWindow] = [],
        turnDurationSeconds: TimeInterval? = nil
    ) {
        self.model = model
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreateTokens = cacheCreateTokens
        self.contextUsedTokens = contextUsedTokens
        self.contextWindowTokens = contextWindowTokens
        self.reportedContextPercent = reportedContextPercent
        self.quotaWindows = quotaWindows
        self.turnDurationSeconds = turnDurationSeconds
    }

    public var contextPercent: Int? {
        if let reported = reportedContextPercent {
            return max(0, min(100, reported))
        }
        guard let used = contextUsedTokens, let window = contextWindowTokens, window > 0 else {
            return nil
        }
        return max(0, min(100, Int((Double(used) / Double(window) * 100.0).rounded())))
    }

    public var isEmpty: Bool {
        (model?.isEmpty ?? true)
            && inputTokens == nil
            && outputTokens == nil
            && contextUsedTokens == nil
            && reportedContextPercent == nil
            && quotaWindows.isEmpty
            && turnDurationSeconds == nil
    }
}

public struct AgentPendingUserInput: Equatable, Codable, Sendable {
    public var callID: String
    public var argumentsJSON: String

    public init(callID: String, argumentsJSON: String) {
        self.callID = callID
        self.argumentsJSON = argumentsJSON
    }
}

public struct AgentTrackATranscript: Equatable, Codable, Sendable {
    public var userPrompt: String?
    public var assistantMarkdown: String?
    public var thinkingPreview: String?
    public var recentTools: [AgentToolSummary]
    public var narrationSteps: [String] = []
    public var totalToolCount: Int = 0
    public var turnState: AgentTranscriptTurnState = .completed
    public var usage: AgentUsageSnapshot? = nil
    /// Unanswered Codex `request_user_input` tool call currently blocking the turn, if any.
    public var pendingUserInput: AgentPendingUserInput? = nil

    public init(
        userPrompt: String? = nil,
        assistantMarkdown: String? = nil,
        thinkingPreview: String? = nil,
        recentTools: [AgentToolSummary] = [],
        narrationSteps: [String] = [],
        totalToolCount: Int = 0,
        turnState: AgentTranscriptTurnState = .completed,
        usage: AgentUsageSnapshot? = nil,
        pendingUserInput: AgentPendingUserInput? = nil
    ) {
        self.userPrompt = userPrompt
        self.assistantMarkdown = assistantMarkdown
        self.thinkingPreview = thinkingPreview
        self.recentTools = recentTools
        self.narrationSteps = narrationSteps
        self.totalToolCount = totalToolCount
        self.turnState = turnState
        self.usage = usage
        self.pendingUserInput = pendingUserInput
    }

    public var isEmpty: Bool {
        (userPrompt?.isEmpty ?? true) &&
        (assistantMarkdown?.isEmpty ?? true) &&
        (thinkingPreview?.isEmpty ?? true) &&
        recentTools.isEmpty &&
        narrationSteps.isEmpty &&
        pendingUserInput == nil
    }
}

public typealias FeishuTrackATranscript = AgentTrackATranscript

public struct AgentTrackBViewport: Equatable, Codable, Sendable {
    public var viewportTail: String
    public var interactivePromptHint: String?
    public var interactiveChoices: [AgentInteractiveChoice] = []
    public var totalLineCount: Int = 0
    public var startLine: Int = 1
    public var endLine: Int = 1
    public var scrollOffset: Int = 0
    public var isLikelyWorking: Bool = false

    public init(
        viewportTail: String,
        interactivePromptHint: String? = nil,
        interactiveChoices: [AgentInteractiveChoice] = [],
        totalLineCount: Int = 0,
        startLine: Int = 1,
        endLine: Int = 1,
        scrollOffset: Int = 0,
        isLikelyWorking: Bool = false
    ) {
        self.viewportTail = viewportTail
        self.interactivePromptHint = interactivePromptHint
        self.interactiveChoices = interactiveChoices
        self.totalLineCount = totalLineCount
        self.startLine = startLine
        self.endLine = endLine
        self.scrollOffset = scrollOffset
        self.isLikelyWorking = isLikelyWorking
    }

    public var isEmpty: Bool {
        viewportTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public typealias FeishuTrackBViewport = AgentTrackBViewport

/// Latest-turn summaries of Claude Code and Codex/TRAE records, plus shared text helpers. The record
/// itself is found and read by the agent's adapter (`CodingAgentAdapter`), which calls these.
public enum AgentTranscriptExtractor: Sendable {
    private static let activeFileAgeThreshold: TimeInterval = 10.0

    /// Strips ANSI CSI/OSC escape sequences (including intermediates) from raw terminal or CLI text.
    public static func stripANSI(_ raw: String) -> String {
        FeishuTerminalOutputSegmenter.stripANSI(raw)
    }

    public static func isTraexProgram(_ lower: String) -> Bool {
        CodingAgent.isTraexText(lower)
    }

    /// Parses `.jsonl` text into record steps (tests and callers holding raw text).
    public static func jsonSteps(_ rawContent: String) -> [[String: Any]] {
        rawContent.components(separatedBy: .newlines).compactMap { line in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    public static func parseClaudeJSONL(_ rawContent: String, fileAgeSeconds: TimeInterval = 999) -> FeishuTrackATranscript? {
        summarizeClaude(jsonSteps(rawContent), fileAgeSeconds: fileAgeSeconds)
    }

    /// The latest turn of a Claude Code record. `fileAgeSeconds` settles a turn without an explicit
    /// stop as completed once the record has been quiet for 10 s.
    public static func summarizeClaude(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> FeishuTrackATranscript? {
        struct ParsedLine {
            let dict: [String: Any]
            let type: String
        }
        let parsed = steps.compactMap { step in (step["type"] as? String).map { ParsedLine(dict: step, type: $0) } }
        guard !parsed.isEmpty else { return nil }

        var lastUserIndex: Int?
        var latestUserPrompt: String?
        for i in stride(from: parsed.count - 1, through: 0, by: -1) {
            if parsed[i].type == "user", let prompt = extractClaudeUserPrompt(parsed[i].dict) {
                lastUserIndex = i
                latestUserPrompt = prompt
                break
            }
        }

        let startIndex = lastUserIndex.map { $0 + 1 } ?? 0
        var deliverableSegments: [String] = []
        var narrationSteps: [String] = []
        var thinkingPreview: String?
        var tools: [FeishuToolSummary] = []
        var explicitTurnDone: Bool?
        var usageSnapshot = AgentUsageSnapshot()

        if startIndex >= parsed.count {
            // Genuine user prompt was just written; assistant hasn't responded yet
            explicitTurnDone = (fileAgeSeconds < activeFileAgeThreshold) ? false : true
        } else {
            for i in startIndex..<parsed.count {
                let entry = parsed[i]
                switch entry.type {
                case "assistant":
                    guard let message = entry.dict["message"] as? [String: Any],
                          let content = message["content"] as? [[String: Any]] else { continue }
                    if let m = message["model"] as? String, !m.isEmpty {
                        usageSnapshot.model = m
                    }
                    if let rawUsage = message["usage"] as? [String: Any] {
                        let input = (rawUsage["input_tokens"] as? NSNumber)?.intValue ?? 0
                        let output = (rawUsage["output_tokens"] as? NSNumber)?.intValue ?? 0
                        let cacheRead = (rawUsage["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0
                        let cacheCreate = (rawUsage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
                        let totalCtx = input + cacheRead + cacheCreate
                        if totalCtx > 0 {
                            usageSnapshot.inputTokens = input
                            usageSnapshot.cacheReadTokens = cacheRead
                            usageSnapshot.cacheCreateTokens = cacheCreate
                            usageSnapshot.contextUsedTokens = totalCtx
                            let lowerModel = (usageSnapshot.model ?? "").lowercased()
                            // Claude transcripts omit context_window_size and newer 1M models no longer
                            // always carry a `[1m]` suffix; avoid fabricating a 200k ceiling when unknown.
                            // Authoritative context % comes from the local statusLine snapshot when enabled.
                            usageSnapshot.contextWindowTokens = lowerModel.contains("[1m]") ? 1_000_000 : nil
                        }
                        if output > 0 {
                            usageSnapshot.outputTokens = (usageSnapshot.outputTokens ?? 0) + output
                        }
                    }
                    let stopReason = message["stop_reason"] as? String
                    var sawToolUseInMessage = false

                    for block in content {
                        guard let blockType = block["type"] as? String else { continue }
                        switch blockType {
                        case "text":
                            if let text = block["text"] as? String {
                                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty, deliverableSegments.last != trimmed {
                                    deliverableSegments.append(trimmed)
                                }
                            }
                        case "thinking":
                            if let thinking = block["thinking"] as? String {
                                let trimmed = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { thinkingPreview = truncateInline(trimmed, maxLength: 180) }
                            }
                        case "tool_use":
                            sawToolUseInMessage = true
                            // Any text emitted BEFORE a tool call is interim narration rather than the closing deliverable
                            if !deliverableSegments.isEmpty {
                                for segment in deliverableSegments {
                                    let compact = truncateInline(segment, maxLength: 140)
                                    if !compact.isEmpty, narrationSteps.last != compact {
                                        narrationSteps.append(compact)
                                    }
                                }
                                deliverableSegments.removeAll(keepingCapacity: true)
                            }
                            if let name = block["name"] as? String {
                                let input = block["input"] as? [String: Any]
                                let detail = summarizeToolInput(name: name, input: input)
                                tools.append(FeishuToolSummary(name: name, detail: detail))
                            }
                        default:
                            break
                        }
                    }

                    if sawToolUseInMessage || stopReason == "tool_use" {
                        explicitTurnDone = false
                    } else if stopReason == "end_turn" || stopReason == "stop_sequence" {
                        explicitTurnDone = true
                    } else {
                        explicitTurnDone = nil
                    }

                case "user":
                    // A `tool_result` user message means Claude is still mid-turn processing tool output
                    explicitTurnDone = false

                case "result":
                    explicitTurnDone = true

                case "system":
                    let subtype = (entry.dict["subtype"] as? String) ?? ""
                    if subtype == "turn_duration" || subtype == "stop_hook_summary" {
                        explicitTurnDone = true
                    }
                    if subtype == "turn_duration",
                       let durationMs = (entry.dict["durationMs"] as? NSNumber)?.doubleValue,
                       durationMs > 0 {
                        usageSnapshot.turnDurationSeconds = durationMs / 1000.0
                    }

                default:
                    break
                }
            }
        }

        let isCompleted: Bool
        if let explicitTurnDone {
            isCompleted = explicitTurnDone || fileAgeSeconds >= activeFileAgeThreshold
        } else {
            isCompleted = fileAgeSeconds >= activeFileAgeThreshold
        }

        let markdown = deliverableSegments.isEmpty ? nil : deliverableSegments.joined(separator: "\n\n")
        let result = FeishuTrackATranscript(
            userPrompt: latestUserPrompt.map { truncateInline($0, maxLength: 240) },
            assistantMarkdown: markdown,
            thinkingPreview: markdown == nil ? thinkingPreview : nil,
            recentTools: Array(tools.suffix(8)),
            narrationSteps: Array(narrationSteps.suffix(6)),
            totalToolCount: tools.count,
            turnState: isCompleted ? .completed : .streaming,
            usage: usageSnapshot.isEmpty ? nil : usageSnapshot
        )
        return result.isEmpty ? nil : result
    }

    /// Parses Codex and TRAE CLI (`traex`) rollout `.jsonl` lines into a structured Track A summary for the latest turn.
    public static func parseCodexJSONL(_ rawContent: String, fileAgeSeconds: TimeInterval = 999) -> FeishuTrackATranscript? {
        summarizeCodex(jsonSteps(rawContent), fileAgeSeconds: fileAgeSeconds)
    }

    /// The latest turn of a Codex or TRAE CLI rollout.
    public static func summarizeCodex(_ steps: [[String: Any]], fileAgeSeconds: TimeInterval) -> FeishuTrackATranscript? {
        guard !steps.isEmpty else { return nil }

        var latestUserPrompt: String?
        var deliverableSegments: [String] = []
        var narrationSteps: [String] = []
        var tools: [FeishuToolSummary] = []
        var explicitTurnDone: Bool?
        var usageSnapshot = AgentUsageSnapshot()

        func parseCodexRateLimitWindow(_ obj: [String: Any]?) -> AgentQuotaWindow? {
            guard let obj,
                  let used = (obj["used_percent"] as? NSNumber)?.doubleValue,
                  let windowMins = (obj["window_minutes"] as? NSNumber)?.intValue,
                  windowMins > 0 else {
                return nil
            }
            let resetsAt: Date?
            if let ts = (obj["resets_at"] as? NSNumber)?.doubleValue, ts > 0 {
                resetsAt = Date(timeIntervalSince1970: ts)
            } else {
                resetsAt = nil
            }
            return AgentQuotaWindow(
                windowMinutes: windowMins,
                usedPercent: max(0, min(100, Int(used.rounded()))),
                resetsAt: resetsAt
            )
        }

        func flushDeliverablesToNarration() {
            guard !deliverableSegments.isEmpty else { return }
            for segment in deliverableSegments {
                let compact = truncateInline(segment, maxLength: 140)
                if !compact.isEmpty, narrationSteps.last != compact {
                    narrationSteps.append(compact)
                }
            }
            deliverableSegments.removeAll(keepingCapacity: true)
        }

        var pendingUserInput: AgentPendingUserInput? = nil

        func recordToolCall(name: String, rawArguments: String?, callID: String? = nil) {
            flushDeliverablesToNarration()
            var detail = ""
            if let rawArguments {
                let trimmedArgs = rawArguments.trimmingCharacters(in: .whitespacesAndNewlines)
                if let argsData = trimmedArgs.data(using: .utf8),
                   let argsDict = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] {
                    detail = summarizeToolInput(name: name, input: argsDict)
                } else if !trimmedArgs.isEmpty {
                    detail = truncateInline(trimmedArgs, maxLength: 44)
                }
                if name == "request_user_input", !trimmedArgs.isEmpty {
                    let resolvedCallID = (callID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "codex-ui-\(tools.count)"
                    pendingUserInput = AgentPendingUserInput(callID: resolvedCallID, argumentsJSON: trimmedArgs)
                }
            }
            tools.append(FeishuToolSummary(name: name, detail: detail))
            explicitTurnDone = false
        }

        func clearPendingUserInputIfMatched(callID: String?) {
            guard let current = pendingUserInput else { return }
            let trimmed = callID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty || trimmed == current.callID {
                pendingUserInput = nil
            }
        }

        func recordAssistantMessageParts(_ content: [[String: Any]]) {
            for part in content {
                if let text = (part["text"] as? String) ?? (part["output_text"] as? String) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !deliverableSegments.contains(trimmed) {
                        deliverableSegments.append(trimmed)
                    }
                }
            }
        }

        for dict in steps {
            guard let type = dict["type"] as? String else { continue }
            let payload = dict["payload"] as? [String: Any] ?? dict

            if type == "event_msg", let eventType = payload["type"] as? String {
                switch eventType {
                case "user_message":
                    if let msg = payload["message"] as? String {
                        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            latestUserPrompt = trimmed
                            deliverableSegments.removeAll()
                            narrationSteps.removeAll()
                            tools.removeAll()
                            pendingUserInput = nil
                            explicitTurnDone = false
                        }
                    }
                case "task_started", "turn_started":
                    explicitTurnDone = false
                case "agent_message":
                    if let msg = payload["message"] as? String {
                        let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, !deliverableSegments.contains(trimmed) {
                            deliverableSegments.append(trimmed)
                        }
                    }
                case "task_complete", "turn_complete", "turn_aborted":
                    if deliverableSegments.isEmpty, let finalMsg = payload["last_agent_message"] as? String {
                        let trimmed = finalMsg.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            deliverableSegments.append(trimmed)
                        }
                    }
                    explicitTurnDone = true
                    pendingUserInput = nil
                case "token_count":
                    if let info = payload["info"] as? [String: Any] {
                        if let lastUsage = info["last_token_usage"] as? [String: Any] {
                            let input = (lastUsage["input_tokens"] as? NSNumber)?.intValue ?? 0
                            let cached = (lastUsage["cached_input_tokens"] as? NSNumber)?.intValue ?? 0
                            let output = (lastUsage["output_tokens"] as? NSNumber)?.intValue ?? 0
                            let totalTokens = (lastUsage["total_tokens"] as? NSNumber)?.intValue ?? (input + output)
                            if input > 0 || output > 0 {
                                usageSnapshot.inputTokens = input
                                usageSnapshot.cacheReadTokens = cached
                                usageSnapshot.outputTokens = output
                                usageSnapshot.contextUsedTokens = totalTokens
                            }
                        }
                        if let window = (info["model_context_window"] as? NSNumber)?.intValue, window > 0 {
                            usageSnapshot.contextWindowTokens = window
                        }
                    }
                    if let rateLimits = payload["rate_limits"] as? [String: Any] {
                        var windows: [AgentQuotaWindow] = []
                        if let primary = parseCodexRateLimitWindow(rateLimits["primary"] as? [String: Any]) {
                            windows.append(primary)
                        }
                        if let secondary = parseCodexRateLimitWindow(rateLimits["secondary"] as? [String: Any]) {
                            windows.append(secondary)
                        }
                        if !windows.isEmpty {
                            usageSnapshot.quotaWindows = windows
                        }
                    }
                default:
                    break
                }
            } else if type == "turn_context" || type == "session_meta" {
                if let m = payload["model"] as? String, !m.isEmpty {
                    usageSnapshot.model = m
                }
            } else if type == "response_item", let itemType = payload["type"] as? String {
                if itemType == "function_call", let name = payload["name"] as? String {
                    recordToolCall(name: name, rawArguments: payload["arguments"] as? String, callID: payload["call_id"] as? String)
                } else if itemType == "function_call_output" {
                    clearPendingUserInputIfMatched(callID: payload["call_id"] as? String)
                } else if itemType == "custom_tool_call", let name = payload["name"] as? String {
                    recordToolCall(name: name, rawArguments: (payload["input"] as? String) ?? (payload["arguments"] as? String), callID: payload["call_id"] as? String)
                } else if itemType == "message", (payload["role"] as? String) == "assistant",
                          let content = payload["content"] as? [[String: Any]] {
                    recordAssistantMessageParts(content)
                }
            } else if type == "history_mutation",
                      (payload["operation"] as? String) == "append",
                      let items = payload["items"] as? [[String: Any]] {
                for item in items {
                    guard let itemType = item["type"] as? String else { continue }
                    if itemType == "function_call", let name = item["name"] as? String {
                        recordToolCall(name: name, rawArguments: item["arguments"] as? String, callID: item["call_id"] as? String)
                    } else if itemType == "function_call_output" {
                        clearPendingUserInputIfMatched(callID: item["call_id"] as? String)
                    } else if itemType == "custom_tool_call", let name = item["name"] as? String {
                        recordToolCall(name: name, rawArguments: (item["input"] as? String) ?? (item["arguments"] as? String), callID: item["call_id"] as? String)
                    } else if itemType == "message", let role = item["role"] as? String,
                              let content = item["content"] as? [[String: Any]] {
                        if role == "assistant" {
                            recordAssistantMessageParts(content)
                        } else if role == "user" {
                            let texts = content.compactMap { part -> String? in
                                guard let text = part["text"] as? String else { return nil }
                                return cleanCodexHistoryUserPrompt(text)
                            }
                            let joined = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                            if !joined.isEmpty {
                                latestUserPrompt = joined
                                deliverableSegments.removeAll()
                                narrationSteps.removeAll()
                                tools.removeAll()
                                pendingUserInput = nil
                                explicitTurnDone = false
                            }
                        }
                    }
                }
            }
        }

        let isCompleted: Bool
        if explicitTurnDone == true {
            isCompleted = true
        } else {
            isCompleted = fileAgeSeconds >= activeFileAgeThreshold
        }

        let markdown = deliverableSegments.isEmpty ? nil : deliverableSegments.joined(separator: "\n\n")
        let result = FeishuTrackATranscript(
            userPrompt: latestUserPrompt.map { truncateInline($0, maxLength: 240) },
            assistantMarkdown: markdown,
            thinkingPreview: nil,
            recentTools: Array(tools.suffix(8)),
            narrationSteps: Array(narrationSteps.suffix(6)),
            totalToolCount: tools.count,
            turnState: isCompleted ? .completed : .streaming,
            usage: usageSnapshot.isEmpty ? nil : usageSnapshot,
            pendingUserInput: pendingUserInput
        )
        return result.isEmpty ? nil : result
    }

    private static func cleanCodexHistoryUserPrompt(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("# AGENTS.md")
            || trimmed.hasPrefix("<INSTRUCTIONS>")
            || trimmed.hasPrefix("<environment_context>")
            || trimmed.hasPrefix("<user_instructions>")
            || trimmed.hasPrefix("<permissions instructions>")
            || trimmed.hasPrefix("<collaboration_mode>")
            || trimmed.hasPrefix("<skills_instructions>")
            || trimmed.hasPrefix("<app-context>") {
            return nil
        }
        return cleanUserPromptText(trimmed)
    }

    private static func extractClaudeUserPrompt(_ dict: [String: Any]) -> String? {
        if dict["isMeta"] as? Bool == true { return nil }
        if dict["isSidechain"] as? Bool == true { return nil }
        if ClaudeTranscriptRenderer.isSyntheticCompactionStep(dict) { return nil }
        guard let message = dict["message"] as? [String: Any] else { return nil }
        if let text = message["content"] as? String {
            return cleanUserPromptText(text)
        }
        if let blocks = message["content"] as? [[String: Any]] {
            if blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) {
                return nil
            }
            let texts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text", let text = block["text"] as? String else { return nil }
                return cleanUserPromptText(text)
            }
            let joined = texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    private static func cleanUserPromptText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("<command-name>")
            || trimmed.hasPrefix("<local-command-")
            || trimmed.hasPrefix("[Request interrupted")
            || ClaudeTranscriptRenderer.isCompactionSummaryText(trimmed) {
            return nil
        }
        return trimmed
    }

    public static func summarizeToolInput(name: String, input: [String: Any]?) -> String {
        guard let input else { return "" }
        if let command = (input["command"] as? String) ?? (input["cmd"] as? String) ?? (input["CommandLine"] as? String) {
            return truncateInline(command, maxLength: 44)
        }
        if let filePath = (input["file_path"] as? String) ?? (input["path"] as? String) ?? (input["Path"] as? String) {
            return URL(fileURLWithPath: filePath).lastPathComponent
        }
        if let pattern = (input["pattern"] as? String) ?? (input["glob_pattern"] as? String) ?? (input["query"] as? String) {
            return truncateInline(pattern, maxLength: 36)
        }
        return ""
    }

    /// Fast UTF-8 byte subsequence check for ASCII needles, avoiding Foundation's locale/grapheme-cluster
    /// `StringProtocol.contains` bridging overhead on hot terminal/transcript scanning paths.
    public static func utf8ContainsASCII(_ haystack: String, needle: String) -> Bool {
        let needleUTF8 = needle.utf8
        let nCount = needleUTF8.count
        guard nCount > 0 else { return true }
        if let outer: Bool? = haystack.utf8.withContiguousStorageIfAvailable({ hBuf in
            needleUTF8.withContiguousStorageIfAvailable { nBuf -> Bool in
                let hCount = hBuf.count
                guard hCount >= nCount, let hBase = hBuf.baseAddress, let nBase = nBuf.baseAddress else {
                    return false
                }
                let first = nBase[0]
                if nCount == 1 {
                    return memchr(hBase, Int32(first), hCount) != nil
                }
                let lastStart = hCount - nCount
                var offset = 0
                while offset <= lastStart {
                    guard let found = memchr(hBase.advanced(by: offset), Int32(first), lastStart - offset + 1) else {
                        return false
                    }
                    let pos = hBase.distance(to: found.assumingMemoryBound(to: UInt8.self))
                    if memcmp(hBase.advanced(by: pos + 1), nBase.advanced(by: 1), nCount - 1) == 0 {
                        return true
                    }
                    offset = pos + 1
                }
                return false
            }
        }), let result = outer {
            return result
        }
        return haystack.contains(needle)
    }

    /// Native line splitter matching `.components(separatedBy: .newlines)` semantics on standard LF/CRLF/CR
    /// inputs without Objective-C `__NSCFString` bridging overhead.
    public static func splitLinesFast(_ text: String) -> [String] {
        guard !text.isEmpty else { return [""] }
        // Fast native UTF-8 path when contiguous (covers nearly all Swift strings).
        if let outer: [String]? = text.utf8.withContiguousStorageIfAvailable({ buf -> [String]? in
            guard let base = buf.baseAddress else { return [""] }
            let count = buf.count
            // Fall back to scalar scan only if uncommon Unicode line separators (NEL U+0085, LS/PS U+2028/2029)
            // or VT/FF (0x0B/0x0C) appear.
            var lines: [String] = []
            lines.reserveCapacity(16)
            var start = 0
            var i = 0
            while i < count {
                let b = base[i]
                if b == 0x0A || b == 0x0D {
                    let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: i - start)
                    lines.append(String(decoding: slice, as: UTF8.self))
                    // Match `components(separatedBy: .newlines)` which splits `\r\n` into two separators,
                    // keeping `\r` and `\n` handling 100% consistent with callers that filter/collapse blanks.
                    i += 1
                    start = i
                } else if b == 0x0B || b == 0x0C || (b == 0xC2 && i + 1 < count && base[i + 1] == 0x85)
                            || (b == 0xE2 && i + 2 < count && base[i + 1] == 0x80 && (base[i + 2] == 0xA8 || base[i + 2] == 0xA9)) {
                    return nil
                } else {
                    i += 1
                }
            }
            let tail = UnsafeBufferPointer(start: base.advanced(by: start), count: count - start)
            lines.append(String(decoding: tail, as: UTF8.self))
            return lines
        }), let fast = outer {
            return fast
        }
        return text.components(separatedBy: .newlines)
    }

    public static func truncateInline(_ text: String, maxLength: Int) -> String {
        guard !text.isEmpty else { return "" }
        let limit = max(0, maxLength)
        var result = ""
        result.reserveCapacity(min(256, max(16, limit + 4)))
        var resultCount = 0
        var pendingSpaces = ""
        var pendingSpaceCount = 0
        var hasContent = false
        var needsLineSeparator = false
        var truncated = false

        @inline(__always)
        func isHorizontalWhitespace(_ ch: Character) -> Bool {
            if ch == " " || ch == "\t" { return true }
            if ch.isASCII { return false }
            return ch.unicodeScalars.allSatisfy { CharacterSet.whitespaces.contains($0) }
        }

        for ch in text {
            if ch.isNewline {
                if pendingSpaceCount > 0 {
                    pendingSpaces.removeAll(keepingCapacity: true)
                    pendingSpaceCount = 0
                }
                if hasContent {
                    needsLineSeparator = true
                }
                continue
            }
            if isHorizontalWhitespace(ch) {
                if hasContent && !needsLineSeparator {
                    pendingSpaces.append(ch)
                    pendingSpaceCount += 1
                }
                continue
            }

            // Visible non-whitespace content character.
            if needsLineSeparator {
                needsLineSeparator = false
                if resultCount < limit {
                    result.append(" ")
                    resultCount += 1
                } else {
                    truncated = true
                    break
                }
            } else if pendingSpaceCount > 0 {
                if resultCount + pendingSpaceCount > limit {
                    for sp in pendingSpaces {
                        if resultCount < limit {
                            result.append(sp)
                            resultCount += 1
                        } else {
                            break
                        }
                    }
                    truncated = true
                    break
                }
                result.append(pendingSpaces)
                resultCount += pendingSpaceCount
                pendingSpaces.removeAll(keepingCapacity: true)
                pendingSpaceCount = 0
            }

            hasContent = true
            if resultCount < limit {
                result.append(ch)
                resultCount += 1
            } else {
                truncated = true
                break
            }
        }

        if truncated {
            let keep = max(1, maxLength - 1)
            if resultCount > keep {
                return String(result.prefix(keep)) + "…"
            }
            return result + "…"
        }
        return result
    }
}

public typealias FeishuTranscriptExtractor = AgentTranscriptExtractor

public enum FeishuViewportExtractor: Sendable {
    private static let trailingWhitespaceRegex: NSRegularExpression = compileStaticRegex(
        #"\s+$"#
    )
    private static let tuiStarSpinnerLineRegex: NSRegularExpression = compileStaticRegex(
        #"^[✢✳✶✻✽◐◓◑◒]\s+\S.*(?:…|\.\.\.)"#
    )
    private static let spinnerScalars = CharacterSet(charactersIn: "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
    private static let interactivePromptPatterns: [(regex: NSRegularExpression, label: String)] = [
        (#"(?i)do you want to (proceed|make this edit|run|allow|create|continue|apply)"#, "Confirmation prompt detected in terminal"),
        (#"(?i)\[(y/n|yes/no)\]|\((y/n|yes/no)\)"#, "Yes / No confirmation prompt"),
        (#"(?im)(?:1[\.\)]\s*(?:yes|allow|approve|continue|proceed|允许|同意|继续|确认)\b|^\s*[❯>]\s*1[\.\)]\s+.+\n\s*(?:[❯>▶*\-]\s*)?2[\.\)]\s+)"#, "Interactive numbered menu prompt"),
        (#"(?i)press enter to continue|hit enter"#, "Waiting for Enter key"),
        (#"(?i)allow .*\?|approve .*\?|would you like to .*\?"#, "Permission approval prompt"),
        (#"(?i)answer questions \(enter to select/next|↑/↓ option\s*·\s*←/→ question"#, "Cursor clarifying questions prompt")
    ].map { pattern, label in
        (compileStaticRegex(pattern), label)
    }
    private static let interactivePromptLineHintRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)(press enter|hit enter|\[y/n\]|\(y/n\))"#
    )
    private static let numberedOptionRegex: NSRegularExpression = compileStaticRegex(
        #"^\s*([❯>▶*\-])?\s*([1-6])[\.\)]\s+(.+)$"#
    )
    private static let trailingOptionKeyHintRegex: NSRegularExpression = compileStaticRegex(
        #"\s*\((esc|enter)\)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let yesNoChoiceRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)\[(y/n|yes/no)\]|\((y/n|yes/no)\)"#
    )
    private static let pressEnterChoiceRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)press enter to continue|hit enter"#
    )

    private static func trimTrailingWhitespace(_ text: String) -> String {
        guard let lastScalar = text.unicodeScalars.last, lastScalar.properties.isWhitespace else {
            return text
        }
        let ns = text as NSString
        return trailingWhitespaceRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
    }

    /// Extracts Track B (Fugue C-engine terminal viewport window, scrollback position, working indicator, and interactive choices)
    /// from `TerminalPane.capture()`.
    public static func extract(
        from rawCapture: String,
        maxLines: Int = 16,
        scrollOffsetLines: Int = 0
    ) -> FeishuTrackBViewport? {
        let rawLines = AgentTranscriptExtractor.splitLinesFast(rawCapture)
        var cleaned: [String] = []
        cleaned.reserveCapacity(rawLines.count)
        var previousBlank = false

        for line in rawLines {
            let dePUA = FeishuTerminalOutputSegmenter.stripPrivateUseGlyphs(line)
            let rightTrimmed = trimTrailingWhitespace(dePUA)
            if rightTrimmed.trimmingCharacters(in: .whitespaces).isEmpty {
                if !previousBlank && !cleaned.isEmpty {
                    cleaned.append("")
                    previousBlank = true
                }
            } else {
                cleaned.append(rightTrimmed)
                previousBlank = false
            }
        }

        while cleaned.last?.isEmpty == true {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return nil }

        let total = cleaned.count
        let windowSize = max(1, maxLines)
        let maxOffset = max(0, total - windowSize)
        let clampedOffset = max(0, min(scrollOffsetLines, maxOffset))
        let endIdx = max(1, total - clampedOffset)
        let startIdx = max(0, endIdx - windowSize)
        let windowLines = Array(cleaned[startIdx..<endIdx])
        let tailText = windowLines.joined(separator: "\n")

        let liveBottomLines = Array(cleaned.suffix(12))
        let promptHint = detectInteractivePrompt(in: liveBottomLines)
        let choices = extractInteractiveChoices(in: liveBottomLines, hasPromptHint: promptHint != nil)
        let likelyWorking = (promptHint == nil) && detectLikelyWorking(in: liveBottomLines)

        return FeishuTrackBViewport(
            viewportTail: tailText,
            interactivePromptHint: promptHint,
            interactiveChoices: choices,
            totalLineCount: total,
            startLine: startIdx + 1,
            endLine: endIdx,
            scrollOffset: clampedOffset,
            isLikelyWorking: likelyWorking
        )
    }

    /// Lightweight screen activity classification used by Feishu sync without building choice lists
    /// or re-joining/re-splitting lines that are already extracted.
    public static func classifyActivity(from activityLines: [String]) -> (hasInteractivePrompt: Bool, isLikelyWorking: Bool) {
        guard !activityLines.isEmpty else { return (false, false) }
        var cleaned: [String] = []
        cleaned.reserveCapacity(min(20, activityLines.count))
        var previousBlank = false
        for line in activityLines.suffix(20) {
            let dePUA = FeishuTerminalOutputSegmenter.stripPrivateUseGlyphs(line)
            let rightTrimmed = trimTrailingWhitespace(dePUA)
            if rightTrimmed.trimmingCharacters(in: .whitespaces).isEmpty {
                if !previousBlank && !cleaned.isEmpty {
                    cleaned.append("")
                    previousBlank = true
                }
            } else {
                cleaned.append(rightTrimmed)
                previousBlank = false
            }
        }
        while cleaned.last?.isEmpty == true {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return (false, false) }
        let liveBottomLines = cleaned.count > 12 ? Array(cleaned.suffix(12)) : cleaned
        if detectInteractivePrompt(in: liveBottomLines) != nil {
            return (true, false)
        }
        return (false, detectLikelyWorking(in: liveBottomLines))
    }

    private static let tuiStarSpinnerFirstScalars: Set<UInt32> = [
        0x2722, // ✢
        0x2733, // ✳
        0x2736, // ✶
        0x273B, // ✻
        0x273D, // ✽
        0x25D0, // ◐
        0x25D3, // ◓
        0x25D1, // ◑
        0x25D2, // ◒
    ]

    public static func detectLikelyWorking(in bottomLines: [String]) -> Bool {
        let joined = bottomLines.joined(separator: "\n")
        let lowerJoined = joined.lowercased()
        if AgentTranscriptExtractor.utf8ContainsASCII(lowerJoined, needle: "ctrl+c to interrupt")
            || AgentTranscriptExtractor.utf8ContainsASCII(lowerJoined, needle: "ctrl+c to cancel")
            || CompiledScreenChrome.shared.workingMarkers.contains(where: {
                AgentTranscriptExtractor.utf8ContainsASCII(lowerJoined, needle: $0)
            }) {
            return true
        }
        for line in bottomLines {
            // Both TUI star spinners (U+25D0..U+273D) and Braille spinners (U+2800..U+28FF)
            // encode with UTF-8 lead byte 0xE2; skip pure-ASCII lines with zero allocations.
            guard line.utf8.contains(0xE2) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let firstScalar = trimmed.unicodeScalars.first,
               tuiStarSpinnerFirstScalars.contains(firstScalar.value) {
                let ns = trimmed as NSString
                if tuiStarSpinnerLineRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                    return true
                }
            }
            let scalars = Array(line.unicodeScalars)
            let brailleCount = scalars.reduce(0) { $0 + ((0x2800...0x28FF).contains($1.value) ? 1 : 0) }
            // Ignore Braille ASCII art banners (such as OpenAI Codex's block-art logo) where multiple Braille cells appear on one line.
            if brailleCount >= 3 {
                continue
            }
            if FeishuTerminalOutputSegmenter.isBrailleSpinnerStatusLine(trimmed) {
                return true
            }
            if brailleCount > 0 {
                for idx in scalars.indices where spinnerScalars.contains(scalars[idx]) {
                    let prevIsBraille = idx > 0 && (0x2800...0x28FF).contains(scalars[idx - 1].value)
                    let nextIsBraille = idx + 1 < scalars.count && (0x2800...0x28FF).contains(scalars[idx + 1].value)
                    if !prevIsBraille && !nextIsBraille {
                        return true
                    }
                }
            }
        }
        return false
    }

    public static func detectInteractivePrompt(in bottomLines: [String]) -> String? {
        let joined = bottomLines.joined(separator: "\n")
        for item in interactivePromptPatterns {
            if FeishuTerminalOutputSegmenter.matchesRegex(joined, item.regex) {
                for line in bottomLines.reversed() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { continue }
                    if trimmed.hasSuffix("?") || FeishuTerminalOutputSegmenter.matchesRegex(trimmed, interactivePromptLineHintRegex) {
                        return FeishuTranscriptExtractor.truncateInline(trimmed, maxLength: 110)
                    }
                }
                for line in bottomLines.reversed() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        return FeishuTranscriptExtractor.truncateInline(trimmed, maxLength: 110)
                    }
                }
                return item.label
            }
        }
        return nil
    }

    public static func extractInteractiveChoices(in bottomLines: [String], hasPromptHint: Bool) -> [FeishuInteractiveChoice] {
        // 0. Cursor CLI's live AskQuestion checkbox picker (`› [ ] ...`).
        if let cursorQ = CursorAskQuestionParser.parseScreen(bottomLines.joined(separator: "\n")),
           !cursorQ.options.isEmpty {
            return cursorQ.options.enumerated().map { idx, opt in
                let truncated = FeishuTranscriptExtractor.truncateInline("\(idx + 1). \(opt.label)", maxLength: 44)
                return FeishuInteractiveChoice(
                    key: String(idx + 1),
                    label: truncated,
                    isPrimary: opt.isHighlighted || idx == 0,
                    isDanger: false
                )
            }
        }

        // 1. Detect numbered menu options (`❯ 1. Yes`, `  2. Allow all...`, `3) No...`)
        var numberedByIndex: [Int: (text: String, highlighted: Bool)] = [:]
        for line in bottomLines {
            let nsLine = line as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            guard let match = numberedOptionRegex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 4 else { continue }
            let marker = match.range(at: 1).location != NSNotFound ? nsLine.substring(with: match.range(at: 1)) : ""
            let numStr = nsLine.substring(with: match.range(at: 2))
            let rawText = nsLine.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
            if let num = Int(numStr), !rawText.isEmpty {
                let cleanedLabel: String
                if rawText.hasSuffix(")") {
                    let nsRaw = rawText as NSString
                    cleanedLabel = trailingOptionKeyHintRegex.stringByReplacingMatches(
                        in: rawText,
                        range: NSRange(location: 0, length: nsRaw.length),
                        withTemplate: ""
                    )
                } else {
                    cleanedLabel = rawText
                }
                numberedByIndex[num] = (cleanedLabel, !marker.isEmpty)
            }
        }

        if numberedByIndex[1] != nil && (numberedByIndex.count >= 2 || hasPromptHint) {
            let sortedNums = numberedByIndex.keys.sorted()
            return sortedNums.compactMap { num -> FeishuInteractiveChoice? in
                guard let entry = numberedByIndex[num] else { return nil }
                let lower = entry.text.lowercased()
                let isDanger = lower.hasPrefix("no") || lower.hasPrefix("cancel") || lower.hasPrefix("reject") || lower.hasPrefix("deny") || lower.hasPrefix("拒绝") || lower.hasPrefix("取消")
                let isPrimary = !isDanger && (entry.highlighted || num == 1)
                let truncated = FeishuTranscriptExtractor.truncateInline("\(num). \(entry.text)", maxLength: 44)
                return FeishuInteractiveChoice(
                    key: String(num),
                    label: truncated,
                    isPrimary: isPrimary,
                    isDanger: isDanger
                )
            }
        }

        guard hasPromptHint else { return [] }
        let joined = bottomLines.joined(separator: "\n")

        // 2. Detect [Y/n] or (yes/no)
        if FeishuTerminalOutputSegmenter.matchesRegex(joined, yesNoChoiceRegex) {
            return [
                FeishuInteractiveChoice(key: "y", label: AgentLocalization.string("Yes (y)"), isPrimary: true, isDanger: false),
                FeishuInteractiveChoice(key: "n", label: AgentLocalization.string("No (n)"), isPrimary: false, isDanger: true)
            ]
        }

        // 3. Detect Press Enter to continue
        if FeishuTerminalOutputSegmenter.matchesRegex(joined, pressEnterChoiceRegex) {
            return [
                FeishuInteractiveChoice(key: "enter", label: AgentLocalization.string("Continue (Enter)"), isPrimary: true, isDanger: false)
            ]
        }

        return []
    }
}

// MARK: - Pure Terminal Window Output Cleaner, Stream Stitcher & Multi-Segment Splitter

public enum FeishuTerminalOutputSegmenter: Sendable {
    public static let defaultMaxSegmentCharacters = 8_000
    /// Raw text per card, folded tool output included. Feishu rejects card JSON over 30 KB; this
    /// leaves room for Card 2.0 shell markup, escaping, and folded tool panel wrappers.
    public static let defaultMaxSegmentBytes = 21_000
    public static let defaultMaxPanelsPerCard = 14

    public struct SegmentSlice: Equatable, Sendable {
        public var text: String
        public var startLine: Int
        public var endLine: Int

        public init(text: String, startLine: Int, endLine: Int) {
            self.text = text
            self.startLine = startLine
            self.endLine = endLine
        }
    }

    private enum BlockStarterKind: Equatable {
        case userPrompt
        case narrative
        case tool
        case continuation
    }

    private static let oscANSIRegex: NSRegularExpression = compileStaticRegex(
        "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)"
    )
    private static let csiANSIRegex: NSRegularExpression = compileStaticRegex(
        "\u{1B}(?:\\[[0-9;?]*[ -/]*[@-~]|[@-Z\\\\-_])"
    )
    private static let leadingPercentRegex: NSRegularExpression = compileStaticRegex(
        #"^\d{1,3}%"#
    )
    public static let dismissableCalloutRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:press\s+|hit\s+)?(?:esc|escape|enter|return|space|q)\s+to\s+(?:dismiss|close|hide|got\s+it)\.?$"#,
        options: [.caseInsensitive]
    )
    public static let numberedMenuPrefixRegex: NSRegularExpression = compileStaticRegex(
        #"^[0-9]+[\.\)]\s"#
    )
    public static let thinkingHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^(Thinking|Working|Reasoning|Compacting)\b"#,
        options: [.caseInsensitive]
    )
    public static let codexToolBulletRegex: NSRegularExpression = compileStaticRegex(
        #"^(Ran|Running|Edited|Editing|Read|Reading|Wrote|Writing|Updated|Updating|Created|Deleted|Searched|Searching|Explored|Exploring|Executed|Executing|Called|Applying patch)\b"#
    )
    public static let arrowToolRegex: NSRegularExpression = compileStaticRegex(
        #"^→\s*(Read|Edit|Write|Bash|Grep|Glob|Shell|Run)\b"#
    )
    public static let toolCallParensRegex: NSRegularExpression = compileStaticRegex(
        #"^[A-Za-z][A-Za-z0-9_:-]*\("#
    )
    private static let toolKeywordRegex: NSRegularExpression = compileStaticRegex(
        #"^(Read|Reading|Edit|Editing|MultiEdit|Write|Writing|Update|Updating|Bash|Run|Running|Delete|Move|Search|Searching|Grep|Glob|LS|List|Fetch|WebFetch|WebSearch|Task|Agent|Subagent|Skill|TodoWrite|TodoRead|NotebookEdit|AskUserQuestion)(\s|:|$)"#
    )
    /// Generic composer placeholders; each agent's own are in its `AgentScreenChrome`.
    private static let emptyPromptPlaceholderRegexes: [NSRegularExpression] = [
        #"^ask\s+anything[.…]*$"#,
        #"^(type|enter|send|write)\s+(a\s+|your\s+)?(message|prompt|instruction|command|follow-?up)\b.*$"#,
        #"^press\s+enter\s+to\b.*$"#
    ].map { compileStaticRegex($0) }

    public static func isComposerPlaceholder(_ lowered: String) -> Bool {
        emptyPromptPlaceholderRegexes.contains { matchesRegex(lowered, $0) } || CompiledScreenChrome.shared.isComposerPlaceholder(lowered)
    }
    private static let contextUsedLeftRegex1: NSRegularExpression = compileStaticRegex(
        #"\bcontext\s+(\d+%?\s*)?(used|left)\b"#
    )
    private static let contextUsedLeftRegex2: NSRegularExpression = compileStaticRegex(
        #"\b\d+%?\s*(tokens\s+)?context\s+(used|left)\b"#
    )
    private static let slashResumeCommandRegex: NSRegularExpression = compileStaticRegex(
        #"^/(?:resume|continue)(?:\s+.*)?$"#,
        options: [.caseInsensitive]
    )
    private static let slashClearCommandRegex: NSRegularExpression = compileStaticRegex(
        #"^/(?:clear|new|reset)(?:[ \t]+.*)?$"#,
        options: [.caseInsensitive]
    )

    /// Every agent's startup banner headline (`AgentScreenChrome.startupBanners`).
    public static var startupBannerHeadlineRegex: NSRegularExpression? { CompiledScreenChrome.shared.startupBanner }
    public static let treeSublineRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:⎿|└─*|├─*)\s*"#
    )
    private static let invisibleStatusScalars = CharacterSet(
        charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{2060}\u{FE0E}\u{FE0F}"
    )
    private static let approvalLineRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)^(?:needs\s+approval\b|do\s+you\s+want\s+to\s+(?:proceed|make\s+this\s+edit|run|allow|create|continue|apply)|allow\s+.+\?|approve\s+.+\?|would\s+you\s+like\s+to\s+.+\?|press\s+enter\s+to\s+continue|hit\s+enter\b)"#
    )
    private static let yesNoPromptRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)(?:\[(?:y/n|yes/no)\]|\((?:y/n|yes/no)\))\s*$"#
    )
    private static let menuChoiceLineRegex: NSRegularExpression = compileStaticRegex(
        #"^\s*(?:[❯>▶*\-]\s*)?[1-9][0-9]*[\.\)]\s+.+$"#
    )
    private static let menuChoiceApprovalOptionRegex: NSRegularExpression = compileStaticRegex(
        #"^[1-9][0-9]*[\.\)]\s+(?:yes|no|allow|approve|deny|reject|cancel|always|never|ok|okay|continue|proceed|skip|retry|abort|允许|同意|拒绝|取消|继续|确认|跳过|重试)(?:\b|$|[\s,，。:：(（])"#,
        options: [.caseInsensitive]
    )
    private static let menuChoiceNavFooterRegex: NSRegularExpression = compileStaticRegex(
        #"(?:esc\s+to\s+(?:cancel|exit|close|dismiss)|(?:enter|return|space)\s+to\s+(?:select|confirm|submit|resume)|↑/↓|up/down|type\s+to\s+(?:search|filter))"#,
        options: [.caseInsensitive]
    )
    private static let menuChoicePickerHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:resume\s+session|select\s+(?:a\s+)?(?:conversation|session)|choose\s+(?:a\s+)?(?:conversation|session)|pick\s+(?:a\s+)?(?:conversation|session))"#,
        options: [.caseInsensitive]
    )

    /// A row that starts with any Unicode Braille pattern (U+2800–U+28FF, covering 6-dot `⠋⠙⠹`,
    /// 8-dot `⣾⣽⣻⢿`, and Cursor CLI's 2-cell Braille spinner frames) followed by whitespace, or bare glyph.
    public static func isBrailleSpinnerStatusLine(_ trimmed: String) -> Bool {
        let filtered = trimmed.unicodeScalars.filter { !invisibleStatusScalars.contains($0) }
        if CursorActivityProbe.isSpinnerStatusLine(String(String.UnicodeScalarView(filtered))) {
            return true
        }
        guard let first = filtered.first, (0x2800...0x28FF).contains(first.value) else { return false }
        let rest = filtered.dropFirst()
        guard let second = rest.first else { return true }
        return CharacterSet.whitespaces.contains(second)
    }

    public static func isInteractiveApprovalHeader(trimmed: String) -> Bool {
        let inner = extractBoxedCalloutInner(trimmed) ?? trimmed
        return matchesRegex(inner, approvalLineRegex) || matchesRegex(inner, yesNoPromptRegex)
    }

    public static func isInteractivePromptLine(trimmed: String) -> Bool {
        if isInteractiveApprovalHeader(trimmed: trimmed) {
            return true
        }
        if AgentInteractiveQuestionParser.isAgentQuestionLine(trimmed) {
            return true
        }
        let inner = extractBoxedCalloutInner(trimmed) ?? trimmed
        if matchesRegex(inner, menuChoiceLineRegex),
           inner.contains("(esc)") || inner.contains("(enter)") || inner.hasPrefix("❯ ") {
            return true
        }
        return false
    }

    /// Context-aware interactive prompt check so genuine user prompts that start with a list number
    /// (e.g. `> 1. 不用 2. 建立MR合并到main...` or `❯ 1. Fix A and 2. Fix B`) are NOT misclassified
    /// as numbered TUI approval menus, while real approval/resume choice lists (`❯ 1. Yes\n  2. No`)
    /// stay classified as interactive prompts.
    public static func isInteractivePromptLine(in lines: [String], at index: Int) -> Bool {
        guard index >= 0, index < lines.count else { return false }
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if isInteractiveApprovalHeader(trimmed: trimmed) {
            return true
        }
        if AgentInteractiveQuestionParser.isAgentQuestionLine(trimmed) {
            return true
        }
        return isNumberedMenuChoice(in: lines, at: index)
    }

    /// Returns `true` when `lines[index]` is a numbered TUI menu option (approval menu or session
    /// resume picker) rather than a real user prompt beginning with `"1. "` or an ordinary Markdown
    /// numbered list in an agent reply (which Track A and TUIs routinely indent with leading spaces).
    public static func isNumberedMenuChoice(in lines: [String], at index: Int) -> Bool {
        guard index >= 0, index < lines.count else { return false }
        let raw = lines[index]
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let inner = extractBoxedCalloutInner(trimmed) ?? trimmed
        let hasHeavyCursor = inner.hasPrefix("❯ ") || inner.hasPrefix("▶ ")
        let rest: String
        if hasHeavyCursor || inner.hasPrefix("> ") || inner.hasPrefix("› ") {
            rest = String(inner.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else {
            rest = inner
        }
        guard matchesRegex(rest, numberedMenuPrefixRegex) else { return false }

        // 1. Explicit TUI keycap hint on the choice itself (`2. No (esc)`, `1. Yes (enter)`).
        let lowerRest = rest.lowercased()
        if lowerRest.contains("(esc)") || lowerRest.contains("(enter)") {
            return true
        }
        // 2. Heavy TUI selection cursor (`❯ ` / `▶ `) combined with an approval verb (`❯ 1. Yes`, `  ❯ 1. 允许执行`).
        //    Plain indentation alone must NOT qualify, because Markdown numbered lists in replies are also indented.
        if hasHeavyCursor, matchesRegex(rest, menuChoiceApprovalOptionRegex) {
            return true
        }

        // 3. Inspect nearby preceding non-blank, non-border lines: walk past contiguous sibling choices
        //    so options 3+ still see an approval/picker header or a sibling carrying a heavy cursor.
        var scannedAboveSiblings = 0
        var contiguousPrevChoices = true
        var sawPrevSiblingChoice = false
        var sawSiblingHeavyCursor = false
        var probe = index - 1
        var steps = 0
        while probe >= 0 && steps < 12 && scannedAboveSiblings < 3 {
            let prevRaw = lines[probe]
            let pTrimmed = prevRaw.trimmingCharacters(in: .whitespaces)
            probe -= 1
            if pTrimmed.isEmpty || isHorizontalBorderLine(pTrimmed) { continue }
            steps += 1
            let pInner = extractBoxedCalloutInner(pTrimmed) ?? pTrimmed
            if isInteractiveApprovalHeader(trimmed: pInner) || matchesRegex(pInner, menuChoicePickerHeaderRegex) {
                return true
            }
            if contiguousPrevChoices, matchesRegex(pInner, menuChoiceLineRegex) {
                sawPrevSiblingChoice = true
                if pInner.hasPrefix("❯ ") || pInner.hasPrefix("▶ ") {
                    sawSiblingHeavyCursor = true
                }
                let pLower = pInner.lowercased()
                if pLower.contains("(esc)") || pLower.contains("(enter)") {
                    return true
                }
            } else {
                contiguousPrevChoices = false
                scannedAboveSiblings += 1
            }
        }
        if sawSiblingHeavyCursor {
            return true
        }

        // 4. Inspect nearby following non-blank, non-border lines for a navigation footer,
        //    keycap hint, or a contiguous sibling choice carrying a heavy selection cursor.
        var scannedBelowSiblings = 0
        var contiguousNextChoices = true
        var sawNextSiblingChoice = false
        probe = index + 1
        steps = 0
        while probe < lines.count && steps < 12 && scannedBelowSiblings < 4 {
            let nTrimmed = lines[probe].trimmingCharacters(in: .whitespaces)
            probe += 1
            if nTrimmed.isEmpty || isHorizontalBorderLine(nTrimmed) { continue }
            steps += 1
            let nInner = extractBoxedCalloutInner(nTrimmed) ?? nTrimmed
            let nLower = nInner.lowercased()
            if nLower.contains("(esc)") || nLower.contains("(enter)") {
                return true
            }
            if contiguousNextChoices, matchesRegex(nInner, menuChoiceLineRegex) {
                sawNextSiblingChoice = true
                if nInner.hasPrefix("❯ ") || nInner.hasPrefix("▶ ") {
                    sawSiblingHeavyCursor = true
                }
            } else {
                contiguousNextChoices = false
                scannedBelowSiblings += 1
                if matchesRegex(nInner, menuChoiceNavFooterRegex) {
                    return true
                }
            }
        }

        if sawSiblingHeavyCursor {
            return true
        }
        if hasHeavyCursor, (sawPrevSiblingChoice || sawNextSiblingChoice) {
            return true
        }
        return false
    }

    public static func matchesRegex(_ text: String, _ regex: NSRegularExpression?) -> Bool {
        guard let regex else { return false }
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func normalizeLineEndings(_ raw: String) -> String {
        guard raw.utf8.contains(0x0D) else { return raw }
        return raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Strips ANSI CSI/OSC escape sequences if any remain in raw text.
    public static func stripANSI(_ raw: String) -> String {
        guard raw.utf8.contains(0x1B) else { return raw }
        let nsOsc = raw as NSString
        let current = oscANSIRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: nsOsc.length),
            withTemplate: ""
        )
        guard current.utf8.contains(0x1B) else { return current }
        let nsCsi = current as NSString
        return csiANSIRegex.stringByReplacingMatches(
            in: current,
            range: NSRange(location: 0, length: nsCsi.length),
            withTemplate: ""
        )
    }

    /// Strips Unicode Private Use Area scalars (Nerd Font / Powerline / Material Design icons `U+E000..U+F8FF`,
    /// `U+F0000..U+FFFFD`, `U+100000..U+10FFFD`) that render as `.LastResort` striped boxes in Feishu cards.
    public static func stripPrivateUseGlyphs(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: isPrivateUseScalar) else { return raw }
        let startedWithSpace = raw.hasPrefix(" ") || raw.hasPrefix("\t")
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        var removedAdjacent = false

        for scalar in raw.unicodeScalars {
            if isPrivateUseScalar(scalar) {
                removedAdjacent = true
                continue
            }
            if removedAdjacent && (0xFE00...0xFE0F).contains(scalar.value) {
                continue
            }
            if scalar == " " && removedAdjacent && scalars.last == " " {
                continue
            }
            scalars.append(scalar)
            if scalar != " " {
                removedAdjacent = false
            }
        }

        var result = String(String.UnicodeScalarView(scalars))
        if !startedWithSpace {
            while result.hasPrefix(" ") {
                result.removeFirst()
            }
        }
        return result
    }

    private static func isPrivateUseScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0xE000...0xF8FF).contains(v)
            || (0xF0000...0xFFFFD).contains(v)
            || (0x100000...0x10FFFD).contains(v)
    }

    private static func isBlockArtScalar(_ scalar: Unicode.Scalar) -> Bool {
        (0x2580...0x259F).contains(scalar.value)
    }

    /// Strips 2-column TUI pixel-art mascots (`▄▀▀▄ ... Antigravity CLI`, `▐▛███▜▌ Claude Code`, etc.)
    /// whose half-block characters deform badly in Feishu's proportional sans-serif card font.
    /// Returns `nil` when the entire line was pure block-art or a redundant `~` mascot-leg echo.
    public static func stripBlockArtMascotLine(_ line: String) -> String? {
        guard line.unicodeScalars.contains(where: isBlockArtScalar) else { return line }
        var idx = line.startIndex
        var sawBlockArt = false
        var trailingSpacesAfterArt = 0

        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " || ch == "\t" {
                if sawBlockArt {
                    trailingSpacesAfterArt += (ch == "\t") ? 4 : 1
                }
                idx = line.index(after: idx)
            } else if ch.unicodeScalars.allSatisfy(isBlockArtScalar) {
                sawBlockArt = true
                trailingSpacesAfterArt = 0
                idx = line.index(after: idx)
            } else {
                break
            }
        }

        guard sawBlockArt else { return line }
        let remainder = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        if remainder.isEmpty {
            return nil
        }
        // Keep genuine progress bars such as `████████░░ 80%` intact.
        if matchesRegex(remainder, leadingPercentRegex) {
            return line
        }
        guard trailingSpacesAfterArt >= 2 else {
            return line
        }
        // Drop lone `~` directory echo on mascot leg rows (`▄▀▀    ▀▀▄     ~`); header already shows `~`.
        if remainder == "~" {
            return nil
        }
        return remainder
    }

    public static func preprocessNormalizedLines(
        from rawCapture: String
    ) -> (cleaned: [String], nonEmptyLines: [String]) {
        let normalized = normalizeLineEndings(stripANSI(rawCapture))
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        var cleaned: [String] = []
        var nonEmptyLines: [String] = []
        cleaned.reserveCapacity(rawLines.count)
        nonEmptyLines.reserveCapacity(rawLines.count)
        var previousBlank = false

        for rawLine in rawLines {
            let dePUA = stripPrivateUseGlyphs(String(rawLine))
            guard let mascotCleaned = stripBlockArtMascotLine(dePUA) else {
                continue
            }
            let rightTrimmed = rightTrimHorizontalWhitespace(mascotCleaned)
            if rightTrimmed.trimmingCharacters(in: .whitespaces).isEmpty {
                if !previousBlank && !cleaned.isEmpty {
                    cleaned.append("")
                    previousBlank = true
                }
            } else {
                cleaned.append(rightTrimmed)
                nonEmptyLines.append(rightTrimmed)
                previousBlank = false
            }
        }
        return (cleaned, nonEmptyLines)
    }

    /// Strips ANSI escape codes, PUA glyphs, and block-art mascots while keeping bottom status/prompt chrome intact
    /// so activity detection (`esc to interrupt`, confirmation prompts `[Y/n]`, active spinners) can inspect it.
    public static func rawActivityLines(from rawCapture: String) -> [String] {
        preprocessNormalizedLines(from: rawCapture).nonEmptyLines
    }

    /// Cleans `TerminalPane.capture()` into normalized terminal window lines with Nerd Font PUA boxes,
    /// pre-agent shell launch echoes, block-art mascots, dismissable startup promo boxes, and bottom idle chrome removed.
    public static func cleanTerminalLines(
        from rawCapture: String,
        viewportSnapshot: TerminalViewportCursorSnapshot? = nil
    ) -> [String] {
        extractCleanAndActivityTailLines(
            from: rawCapture,
            viewportSnapshot: viewportSnapshot,
            maxActivityLines: 0
        ).cleanLines
    }

    /// Single-pass extractor returning both the trailing non-empty activity lines and full cleaned lines
    /// so sync never scans raw capture text twice.
    public static func extractCleanAndActivityTailLines(
        from rawCapture: String,
        viewportSnapshot: TerminalViewportCursorSnapshot? = nil,
        maxActivityLines: Int = 24
    ) -> (rawActivityLines: [String], cleanLines: [String]) {
        let preprocessed = preprocessNormalizedLines(from: rawCapture)
        let activityTail = maxActivityLines > 0
            ? Array(preprocessed.nonEmptyLines.suffix(maxActivityLines))
            : []
        var cleaned = preprocessed.cleaned
        trimLeadingAndTrailingBlanks(&cleaned)
        stripLeadingShellLaunchLines(&cleaned)
        stripCursorStartupWelcomeBlock(&cleaned)
        stripDismissableCalloutBlocks(&cleaned)
        stripFullScreenComposerPanel(&cleaned, viewportSnapshot: viewportSnapshot)
        stripBottomComposerByCursorGeometry(&cleaned, viewportSnapshot: viewportSnapshot)
        stripBottomIdleChrome(&cleaned)
        collapseConsecutiveBlanks(&cleaned)
        return (activityTail, cleaned)
    }

    private static func trimLeadingAndTrailingBlanks(_ lines: inout [String]) {
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
    }

    private static func collapseConsecutiveBlanks(_ lines: inout [String]) {
        trimLeadingAndTrailingBlanks(&lines)
        guard lines.count > 1 else { return }
        var compact: [String] = []
        compact.reserveCapacity(lines.count)
        var prevBlank = false
        for line in lines {
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if isBlank {
                if !prevBlank {
                    compact.append("")
                    prevBlank = true
                }
            } else {
                compact.append(line)
                prevBlank = false
            }
        }
        lines = compact
    }

    private static let shellAgentLaunchRegex: NSRegularExpression = {
        let escapedTokens = CodingAgent.allShellLaunchTokens
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        return compileStaticRegex(
            #"^(?:.*[✔✓✗✘%$#➜❯λ]\s+|[❯$%]\s+)?(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*)?(?:env\s+(?:-\S+\s+)*)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"[^"]*"|\S+)\s+)*(?:npx\s+|bunx\s+)?(?:[\w./~-]+/)?(?:"# + escapedTokens + #")(?:\s+(?:-[A-Za-z0-9-]+|--[A-Za-z0-9-]+(?:=(?:'[^']*'|"[^"]*"|\S+))?|'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|[~./][\w./-]*|[A-Za-z0-9_./:-]+))*\s*$"#
        )
    }()
    /// Cursor's short `agent` alias requires a shell prompt marker, path, `cd ... &&`, or CLI flag
    /// so ordinary narrative lines starting with the word "agent" are never treated as shell commands.
    private static let shellCursorAgentAliasLaunchRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:(?:.*[✔✓✗✘%$#➜❯λ]\s+|[❯$%]\s+)(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*)?(?:env\s+(?:-\S+\s+)*)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"[^"]*"|\S+)\s+)*(?:[\w./~-]+/)?agent|(?:cd\s+(?:'[^']*'|"[^"]*"|\S+)\s*&&\s*|[\w./~-]+/)agent|agent\s+(?:--[A-Za-z0-9-]+|-[A-Za-z]))(?:\s+(?:-[A-Za-z0-9-]+|--[A-Za-z0-9-]+(?:=(?:'[^']*'|"[^"]*"|\S+))?|'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"|[~./][\w./-]*|[A-Za-z0-9_./:-]+))*\s*$"#
    )
    private static let cursorWelcomeHeadlineRegex: NSRegularExpression = compileStaticRegex(
        #"^Cursor\s+(?:Cloud\s+)?Agent(?:\s+\([^)]+\)|\s+[A-Z0-9._-]{2,16})?$"#,
        options: [.caseInsensitive]
    )
    private static let cursorWelcomeVersionRegex: NSRegularExpression = compileStaticRegex(
        #"^v\d{4}\.\d{2}\.\d{2}(?:-[A-Za-z0-9._-]+)?$|^v\d+\.\d+\.\d+(?:-[A-Za-z0-9._-]+)?$"#
    )
    private static let cursorWelcomeTipRegex: NSRegularExpression = compileStaticRegex(
        #"^Tip:\s+\S"#,
        options: [.caseInsensitive]
    )

    /// Returns the number of leading lines belonging to pre-agent shell history (`cd`, `ls`,
    /// shell prompts, and the `agy`/`claude`/`codex`/… launch line itself) before the agent TUI starts.
    public static func preAgentShellPrefixCount(in lines: [String]) -> Int {
        var inCodeFence = false
        var seenTUIConversation = false
        var lastLaunchCut = 0
        var lastBannerStart: Int? = nil

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            if inCodeFence { continue }

            if isShellAgentLaunchCommand(line) {
                let acceptLaunch: Bool
                if trimmed.hasPrefix("❯ ") {
                    let prevTrimmed = idx > 0 ? lines[idx - 1].trimmingCharacters(in: .whitespaces) : ""
                    let hasTwoLinePromptHeader = idx > 0 && !prevTrimmed.isEmpty && !isHorizontalBorderLine(prevTrimmed)
                    acceptLaunch = idx == 0 || hasTwoLinePromptHeader || (!seenTUIConversation && lastBannerStart == nil)
                } else {
                    acceptLaunch = true
                }
                if acceptLaunch {
                    lastLaunchCut = idx + 1
                    lastBannerStart = nil
                    seenTUIConversation = false
                    continue
                }
            }

            if !seenTUIConversation,
               matchesRegex(trimmed, startupBannerHeadlineRegex) {
                if lastBannerStart == nil {
                    lastBannerStart = idx
                }
                continue
            }

            if !line.hasPrefix(" "), !line.hasPrefix("\t"),
               line.hasPrefix("> ") || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty && !isNumberedMenuChoice(in: lines, at: idx) {
                    seenTUIConversation = true
                }
            } else if line.hasPrefix("⏺") || line.hasPrefix("●") {
                seenTUIConversation = true
            }
        }

        var cut = max(lastLaunchCut, lastBannerStart ?? 0)
        if cut > 0 {
            while cut < lines.count && lines[cut].trimmingCharacters(in: .whitespaces).isEmpty {
                cut += 1
            }
        }
        return cut
    }

    /// Strips the pre-TUI shell scrollback and prompt command line (e.g. `cd`, `ls`,
    /// `~ ✔ agy --dangerously-skip-permissions`) echoed by zsh/bash before the interactive agent started.
    private static func stripLeadingShellLaunchLines(_ lines: inout [String]) {
        let cut = preAgentShellPrefixCount(in: lines)
        guard cut > 0 else { return }
        lines.removeFirst(min(cut, lines.count))
        trimLeadingAndTrailingBlanks(&lines)
    }

    public static func isShellAgentLaunchCommand(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 320 else { return false }
        // Never treat TUI user prompts (`> ...`, `› ...`) as shell launch lines.
        if trimmed.hasPrefix("> ") || trimmed.hasPrefix("› ") {
            return false
        }
        // Fast UTF-8 pre-filter: 99%+ of terminal lines contain no known agent CLI launch token,
        // avoiding ICU `NSRegularExpression` backtracking and UTF-8->UTF-16 bridging on every row.
        var hasLaunchToken = false
        for token in CodingAgent.allShellLaunchTokens {
            if AgentTranscriptExtractor.utf8ContainsASCII(trimmed, needle: token) {
                hasLaunchToken = true
                break
            }
        }
        let hasCursorAgentAlias = AgentTranscriptExtractor.utf8ContainsASCII(trimmed, needle: "agent")
        guard hasLaunchToken || hasCursorAgentAlias else { return false }
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        if hasLaunchToken, shellAgentLaunchRegex.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
        return hasCursorAgentAlias && shellCursorAgentAliasLaunchRegex.firstMatch(in: trimmed, range: range) != nil
    }

    /// Returns the exclusive end index of a Cursor CLI welcome block starting at `startIndex`
    /// (`Cursor Agent` / `Cursor Cloud Agent`, version `v2026.xx.xx-...`, rotating `Tip: ...`,
    /// persistent-session notice, and ASCII welcome splash), or `nil` if `lines[startIndex]` is not one.
    ///
    /// When `requireMetadata` is `true` (used for Ink resize/redraw duplicates mid-scrollback),
    /// requires a following version/persistent-session line so narrative mentions of "Cursor Agent" stay untouched.
    public static func cursorStartupWelcomeBlockEnd(
        in lines: [String],
        from startIndex: Int,
        requireMetadata: Bool = false
    ) -> Int? {
        let count = lines.count
        var idx = startIndex
        while idx < count && lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
            idx += 1
        }
        guard idx < count else { return nil }

        func unwrapHeaderLine(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespaces)
            while let first = s.first, first == "│" || first == "┃" {
                s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return s
        }

        func isCursorSplashArt(_ text: String) -> Bool {
            guard !text.isEmpty else { return false }
            let shadeBlockCount = text.unicodeScalars.reduce(0) { acc, scalar in
                acc + ((0x2580...0x259F).contains(scalar.value) ? 1 : 0)
            }
            return shadeBlockCount >= 8
        }

        func isCursorWelcomeMeta(_ text: String) -> Bool {
            if matchesRegex(text, cursorWelcomeVersionRegex) { return true }
            if matchesRegex(text, cursorWelcomeTipRegex) { return true }
            if isCursorSplashArt(text) { return true }
            let lower = text.lowercased()
            if lower == "persistent session active"
                || lower == "this chat keeps running if your terminal or ssh connection closes."
                || lower.hasPrefix("detach: /detach") {
                return true
            }
            return false
        }

        var cursor = idx
        var sawHeadline = false
        let firstUnwrapped = unwrapHeaderLine(lines[cursor])
        if firstUnwrapped.hasPrefix("DEBUG MODE") {
            var next = cursor + 1
            while next < count && lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
            if next < count, matchesRegex(unwrapHeaderLine(lines[next]), cursorWelcomeHeadlineRegex) {
                cursor = next
            }
        }

        while cursor < count && isCursorSplashArt(unwrapHeaderLine(lines[cursor])) {
            sawHeadline = true
            cursor += 1
        }
        if cursor < count, matchesRegex(unwrapHeaderLine(lines[cursor]), cursorWelcomeHeadlineRegex) {
            sawHeadline = true
            cursor += 1
        }
        guard sawHeadline else { return nil }

        var metaRows = 0
        var sawVersionOrSessionMeta = false
        var lastConsumed = cursor
        while cursor < count && metaRows < 6 {
            let unwrapped = unwrapHeaderLine(lines[cursor])
            if unwrapped.isEmpty {
                cursor += 1
                continue
            }
            if isCursorWelcomeMeta(unwrapped) {
                if matchesRegex(unwrapped, cursorWelcomeVersionRegex)
                    || unwrapped.lowercased() == "persistent session active" {
                    sawVersionOrSessionMeta = true
                }
                metaRows += 1
                cursor += 1
                lastConsumed = cursor
            } else {
                break
            }
        }

        if requireMetadata && !sawVersionOrSessionMeta {
            return nil
        }

        while lastConsumed < count && lines[lastConsumed].trimmingCharacters(in: .whitespaces).isEmpty {
            lastConsumed += 1
        }
        return lastConsumed
    }

    public static func cursorStartupWelcomePrefixCount(in lines: [String], startingAt startIndex: Int = 0) -> Int {
        guard let end = cursorStartupWelcomeBlockEnd(in: lines, from: startIndex, requireMetadata: false) else {
            return 0
        }
        return end - startIndex
    }

    private static func stripCursorStartupWelcomeBlock(_ lines: inout [String]) {
        let cut = cursorStartupWelcomePrefixCount(in: lines)
        if cut > 0 {
            lines.removeFirst(min(cut, lines.count))
        }
        var idx = 0
        var inCodeFence = false
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                idx += 1
                continue
            }
            if !inCodeFence, !trimmed.isEmpty,
               let end = cursorStartupWelcomeBlockEnd(in: lines, from: idx, requireMetadata: true) {
                lines.removeSubrange(idx..<end)
                continue
            }
            idx += 1
        }
        trimLeadingAndTrailingBlanks(&lines)
    }

    /// Returns the exclusive end index if `lines[start]` opens Cursor CLI's queued follow-ups box
    /// (`┌─ follow-ups ──...──┐` … `└─────┘`), which holds unsubmitted/steering drafts and shortcuts.
    public static func cursorFollowUpBoxEnd(in lines: [String], from start: Int) -> Int? {
        guard start >= 0 && start < lines.count else { return nil }
        let header = lines[start].trimmingCharacters(in: .whitespaces)
        guard (header.hasPrefix("┌─ follow-ups ") && header.hasSuffix("┐"))
            || (header.hasPrefix("╭─ follow-ups ") && header.hasSuffix("╮")) else {
            return nil
        }
        var end = start + 1
        let limit = min(lines.count, start + 16)
        while end < limit {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if isHorizontalBorderLine(trimmed) && (trimmed.hasPrefix("└") || trimmed.hasPrefix("╰")) {
                return end + 1
            }
            guard extractBoxedCalloutInner(trimmed) != nil else { return nil }
            end += 1
        }
        return nil
    }

    /// Strips dismissable TUI release/promo/tip callout boxes (such as `┃ Introducing Gemini 4 Carbon ... ┃ esc to dismiss`)
    /// and Cursor CLI's queued `┌─ follow-ups ─┐` draft box while preserving interactive confirmation prompts.
    private static func stripDismissableCalloutBlocks(_ lines: inout [String]) {
        guard !lines.isEmpty else { return }
        var idx = 0
        while idx < lines.count {
            if let followUpEnd = cursorFollowUpBoxEnd(in: lines, from: idx) {
                lines.removeSubrange(idx..<followUpEnd)
                continue
            }
            guard let firstInner = extractBoxedCalloutInner(lines[idx]) else {
                idx += 1
                continue
            }
            var end = idx + 1
            var inners = [firstInner]
            while end < lines.count, (end - idx) < 8, let nextInner = extractBoxedCalloutInner(lines[end]) {
                inners.append(nextInner)
                end += 1
            }

            let isDismissable = inners.contains { inner in
                matchesRegex(inner, dismissableCalloutRegex)
            }

            if isDismissable {
                var removeStart = idx
                var removeEnd = end
                if removeStart > 0 && isHorizontalBorderLine(lines[removeStart - 1]) {
                    removeStart -= 1
                }
                if removeEnd < lines.count && isHorizontalBorderLine(lines[removeEnd]) {
                    removeEnd += 1
                }
                lines.removeSubrange(removeStart..<removeEnd)
                idx = max(0, removeStart)
            } else {
                idx = end
            }
        }
    }

    public static func extractBoxedCalloutInner(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "│" || first == "┃" else { return nil }
        var inner = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        if let last = inner.last, last == "│" || last == "┃" {
            inner = String(inner.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return inner
    }

    private static func rightTrimHorizontalWhitespace(_ line: String) -> String {
        var endIdx = line.endIndex
        while endIdx > line.startIndex {
            let prev = line.index(before: endIdx)
            let ch = line[prev]
            if ch == " " || ch == "\t" {
                endIdx = prev
            } else {
                break
            }
        }
        return endIdx == line.endIndex ? line : String(line[..<endIdx])
    }

    /// Agent-agnostic bottom composer slicer: when the live terminal cursor sits inside a bottom
    /// prompt composer (`>`, `❯`, `›` — either parked at `glyphCol...firstTextCol` over placeholder
    /// ghost text, or actively typing/editing an unsubmitted single-line or multi-line draft),
    /// everything from that composer up to the bottom footer chrome is hidden from Feishu cards.
    public static func bottomComposerCursorCutStart(
        in lines: [String],
        viewportSnapshot: TerminalViewportCursorSnapshot?
    ) -> Int? {
        guard !lines.isEmpty,
              let snapshot = viewportSnapshot,
              snapshot.isScrolledToBottom,
              snapshot.cursorRow >= 0,
              snapshot.cursorRow < snapshot.viewportLines.count else {
            return nil
        }

        guard let lastNonEmptyRow = snapshot.viewportLines.lastIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }),
              snapshot.cursorRow <= lastNonEmptyRow,
              (lastNonEmptyRow - snapshot.cursorRow) <= 8 else {
            return nil
        }

        let cursorLine = rightTrimHorizontalWhitespace(stripANSI(snapshot.viewportLines[snapshot.cursorRow]))
        let searchFloor = max(0, lines.count - 12)
        guard let matchIdx = (searchFloor..<lines.count).reversed().first(where: { lines[$0] == cursorLine }) else {
            return nil
        }

        let promptLineIdx: Int
        if let parsed = parsePromptComposerLine(cursorLine),
           snapshot.cursorVisible && snapshot.cursorColumn >= parsed.glyphCol {
            promptLineIdx = matchIdx
        } else if snapshot.cursorVisible,
                  let wrappedPromptIdx = findEnclosingBottomDraftPromptStart(
                      in: lines,
                      cursorMatchIdx: matchIdx,
                      viewportLines: snapshot.viewportLines,
                      cursorRow: snapshot.cursorRow,
                      lastNonEmptyRow: lastNonEmptyRow
                  ) {
            promptLineIdx = wrappedPromptIdx
        } else {
            return nil
        }

        var cutStart = promptLineIdx
        var probe = promptLineIdx - 1
        while probe >= 0 && lines[probe].trimmingCharacters(in: .whitespaces).isEmpty {
            probe -= 1
        }
        if probe >= 0 && isHorizontalBorderLine(lines[probe]) {
            cutStart = probe
        }
        return cutStart
    }

    /// A slash-command panel tall enough to take the whole viewport (agy's `/changelog`, `/diff`)
    /// leaves no composer to anchor on; the conversation sits in scrollback above it. When the
    /// viewport holds nothing but such a panel (it ends in key-hint rows that offer `esc` to leave,
    /// shows no composer and no approval question), its lines are removed from the end of the
    /// capture. Dialogs that must be answered, such as agy's folder-trust question (`enter
    /// Confirm`, no `esc`), stay.
    private static func stripFullScreenComposerPanel(
        _ lines: inout [String],
        viewportSnapshot: TerminalViewportCursorSnapshot?
    ) {
        guard let snapshot = viewportSnapshot, snapshot.isScrolledToBottom else { return }
        let viewport = snapshot.viewportLines.map { rightTrimHorizontalWhitespace(stripPrivateUseGlyphs($0)) }
        guard var tail = viewport.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return }
        var footerRows = 0
        while tail >= 0, footerRows < 2, isBottomFooterHintLine(viewport[tail]),
              !CompiledScreenChrome.shared.isComposerPickerHint(viewport[tail].trimmingCharacters(in: .whitespaces)) {
            footerRows += 1
            tail -= 1
            while tail >= 0 && viewport[tail].trimmingCharacters(in: .whitespaces).isEmpty {
                tail -= 1
            }
        }
        var hintTop = tail
        while hintTop >= 0, CompiledScreenChrome.shared.isComposerPickerHint(viewport[hintTop].trimmingCharacters(in: .whitespaces)) {
            hintTop -= 1
        }
        guard tail >= 0, hintTop < tail,
              viewport[(hintTop + 1)...tail].contains(where: { matchesRegex($0.lowercased(), dismissKeyHintRegex) }),
              composerPickerCutStart(in: viewport, tail: tail) == nil,
              !viewport.contains(where: { parsePromptComposerLine($0) != nil || isEmptyPromptBoxLine($0) }),
              !viewport.contains(where: { isInteractivePromptLine(trimmed: $0.trimmingCharacters(in: .whitespaces)) }),
              let panelTop = viewport.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return
        }
        // The capture ends with the viewport: find the panel's first row among its last rows.
        let firstRow = viewport[panelTop]
        let floor = max(0, lines.count - viewport.count - 2)
        guard let cut = lines[floor...].lastIndex(of: firstRow) else { return }
        lines.removeSubrange(cut..<lines.count)
        trimLeadingAndTrailingBlanks(&lines)
    }

    private static let dismissKeyHintRegex: NSRegularExpression = compileStaticRegex(
        #"\besc\s+(?:go\s+back|close|cancel|dismiss|exit)\b"#
    )

    private static func stripBottomComposerByCursorGeometry(
        _ lines: inout [String],
        viewportSnapshot: TerminalViewportCursorSnapshot?
    ) {
        guard let cutStart = bottomComposerCursorCutStart(in: lines, viewportSnapshot: viewportSnapshot) else {
            return
        }
        lines.removeSubrange(cutStart..<lines.count)
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
    }

    private struct ParsedPromptComposerLine {
        let glyphCol: Int
        let firstTextCol: Int
        let tail: String
        let isEmptyOrPlaceholder: Bool
    }

    private static func parsePromptComposerLine(_ line: String) -> ParsedPromptComposerLine? {
        var col = 0
        var idx = line.startIndex

        while idx < line.endIndex && line[idx] == " " {
            col += 1
            idx = line.index(after: idx)
        }
        if idx < line.endIndex && (line[idx] == "│" || line[idx] == "┃" || line[idx] == "|") {
            col += 1
            idx = line.index(after: idx)
            while idx < line.endIndex && line[idx] == " " {
                col += 1
                idx = line.index(after: idx)
            }
        }

        guard idx < line.endIndex else { return nil }
        let glyph = line[idx]
        guard glyph == ">" || glyph == "❯" || glyph == "›" || CompiledScreenChrome.shared.composerGlyphs.contains(glyph) else { return nil }
        let glyphCol = col
        col += 1
        idx = line.index(after: idx)

        var tail = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        for border in ["│", "┃", "|"] where tail.hasSuffix(border) {
            tail = String(tail.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let strippedTrailingHint = CompiledScreenChrome.shared.strippingTrailingHint(tail)
        let hadTrailingHint = strippedTrailingHint != tail
        tail = strippedTrailingHint
        if tail.isEmpty {
            return ParsedPromptComposerLine(glyphCol: glyphCol, firstTextCol: col, tail: "", isEmptyOrPlaceholder: true)
        }

        // Non-empty text after glyph requires a separating whitespace (excludes `>_ OpenAI Codex`).
        guard idx < line.endIndex && line[idx] == " " else { return nil }
        while idx < line.endIndex && line[idx] == " " {
            col += 1
            idx = line.index(after: idx)
        }
        let firstTextCol = col

        // Never treat arrow tool rows (`→ Read foo.swift`) as a composer unless Cursor's
        // trailing hint (`ctrl+c to stop`) is present on the same line.
        if glyph == "→", !hadTrailingHint, matchesRegex(line.trimmingCharacters(in: .whitespaces), arrowToolRegex) {
            return nil
        }

        // Never treat numbered interactive approval menus (`❯ 1. Yes`) or Y/N prompts as a draft composer.
        if matchesRegex(tail, numberedMenuPrefixRegex) || isInteractivePromptLine(trimmed: tail) {
            return nil
        }

        let placeholderLower = tail.lowercased()
        let isPlaceholder = isComposerPlaceholder(placeholderLower)
        return ParsedPromptComposerLine(
            glyphCol: glyphCol,
            firstTextCol: firstTextCol,
            tail: tail,
            isEmptyOrPlaceholder: isPlaceholder
        )
    }

    private static func isDraftContinuationLine(_ line: String) -> Bool {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        for border in ["│", "┃", "|"] {
            if trimmed.hasPrefix(border) { trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if trimmed.hasSuffix(border) { trimmed = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces) }
        }
        guard !trimmed.isEmpty,
              !isHorizontalBorderLine(line),
              !isBottomFooterHintLine(trimmed),
              !matchesRegex(trimmed, numberedMenuPrefixRegex),
              !isInteractivePromptLine(trimmed: trimmed) else {
            return false
        }
        for prefix in ["⏺", "●", "• ", "⎿", "└", "├", "```", "~~~", "# ", ">", "❯", "›", "→"] where trimmed.hasPrefix(prefix) {
            return false
        }
        return true
    }

    private static func findEnclosingBottomDraftPromptStart(
        in lines: [String],
        cursorMatchIdx: Int,
        viewportLines: [String],
        cursorRow: Int,
        lastNonEmptyRow: Int
    ) -> Int? {
        guard isDraftContinuationLine(lines[cursorMatchIdx]) else { return nil }

        // Ensure everything below cursorRow in viewport is only continuation/border/footer chrome (no agent output below).
        var sawBottomBorder = false
        for row in (cursorRow + 1)..<(lastNonEmptyRow + 1) {
            let trimmed = rightTrimHorizontalWhitespace(stripANSI(viewportLines[row])).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if isHorizontalBorderLine(trimmed) {
                sawBottomBorder = true
                continue
            }
            if isBottomFooterHintLine(trimmed) || (!sawBottomBorder && isDraftContinuationLine(trimmed)) {
                continue
            }
            return nil
        }
        guard sawBottomBorder else { return nil }

        let floor = max(0, cursorMatchIdx - 5)
        var probe = cursorMatchIdx - 1
        while probe >= floor {
            let candidate = lines[probe]
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                probe -= 1
                continue
            }
            if parsePromptComposerLine(candidate) != nil {
                var above = probe - 1
                while above >= 0 && lines[above].trimmingCharacters(in: .whitespaces).isEmpty {
                    above -= 1
                }
                let hasTopBorder = above >= 0 && isHorizontalBorderLine(lines[above])
                return hasTopBorder ? probe : nil
            }
            guard isDraftContinuationLine(candidate) else { return nil }
            probe -= 1
        }
        return nil
    }

    public static func isSlashResumeCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        return matchesRegex(trimmed, slashResumeCommandRegex)
    }

    public static func isSlashClearCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        return matchesRegex(trimmed, slashClearCommandRegex)
    }

    public static func isSlashClearCommand(_ text: String, for agent: CodingAgent?) -> Bool {
        guard isSlashClearCommand(text) else { return false }
        guard let agent else { return true }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = trimmed.split(whereSeparator: { $0.isWhitespace }).first?.lowercased() else {
            return false
        }
        return agent.supportedSlashClearCommands.contains(head)
    }

    private static let bareEnterUTF8Sequences: Set<String> = [
        "\r",
        "\n",
        "\u{1b}[13u",
        "\u{1b}[13;1u",
        "\u{1b}[13;1:1u",
        "\u{1b}[13;1:2u",
        "\u{1b}[27;1;13~",
    ]

    public static func isBareEnterSubmissionBytes(_ data: Data) -> Bool {
        if data.count == 1, data[0] == 0x0d || data[0] == 0x0a {
            return true
        }
        guard let raw = String(data: data, encoding: .utf8) else { return false }
        return bareEnterUTF8Sequences.contains(raw)
    }

    public static func composerClearCommandTail(
        in viewportSnapshot: TerminalViewportCursorSnapshot?,
        agent: CodingAgent?
    ) -> String? {
        guard let snapshot = viewportSnapshot, !snapshot.viewportLines.isEmpty else {
            return nil
        }
        let cleanLines = snapshot.viewportLines.map { rightTrimHorizontalWhitespace(stripANSI($0)) }

        let resolved: (row: Int, parsed: ParsedPromptComposerLine)? = {
            if snapshot.cursorVisible {
                guard cleanLines.indices.contains(snapshot.cursorRow),
                      let parsed = parsePromptComposerLine(cleanLines[snapshot.cursorRow]) else {
                    return nil
                }
                return (snapshot.cursorRow, parsed)
            }
            guard snapshot.isScrolledToBottom else {
                return nil
            }
            guard let lastNonEmpty = cleanLines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                return nil
            }

            let borderWindowStart = max(0, lastNonEmpty - 14)
            let bottomBorderRow = stride(from: lastNonEmpty, through: borderWindowStart, by: -1).first {
                isHorizontalBorderLine(cleanLines[$0])
            }
            if let borderRow = bottomBorderRow {
                // Only inspect inside the bottommost composer box (never jump above a top border
                // into conversation history when the composer wraps or shows a permission dialog).
                let boxTopLimit = max(0, borderRow - 6)
                var scanIdx = borderRow - 1
                var foundInsideBox: (row: Int, parsed: ParsedPromptComposerLine)?
                while scanIdx >= boxTopLimit {
                    let line = cleanLines[scanIdx]
                    if isHorizontalBorderLine(line) {
                        break
                    }
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty {
                        scanIdx -= 1
                        continue
                    }
                    if let parsed = parsePromptComposerLine(line) {
                        foundInsideBox = (scanIdx, parsed)
                        break
                    }
                    if matchesRegex(trimmed, numberedMenuPrefixRegex) || isInteractivePromptLine(trimmed: trimmed) {
                        return nil
                    }
                    scanIdx -= 1
                }
                if let foundInsideBox {
                    return hasSubmittedOutputBelow(row: foundInsideBox.row, in: cleanLines) ? nil : foundInsideBox
                }
                // A single horizontal divider can also sit directly above a borderless composer;
                // inspect only rows below that divider (never above it).
                if borderRow < lastNonEmpty {
                    for rowIdx in stride(from: lastNonEmpty, through: borderRow + 1, by: -1) {
                        if let parsed = parsePromptComposerLine(cleanLines[rowIdx]) {
                            return hasSubmittedOutputBelow(row: rowIdx, in: cleanLines) ? nil : (rowIdx, parsed)
                        }
                    }
                }
                return nil
            }

            let fallbackWindowStart = max(0, lastNonEmpty - 7)
            for rowIdx in stride(from: lastNonEmpty, through: fallbackWindowStart, by: -1) {
                if isHorizontalBorderLine(cleanLines[rowIdx]) {
                    break
                }
                if let parsed = parsePromptComposerLine(cleanLines[rowIdx]) {
                    return hasSubmittedOutputBelow(row: rowIdx, in: cleanLines) ? nil : (rowIdx, parsed)
                }
            }
            return nil
        }()

        guard let (composerRow, parsed) = resolved, !parsed.isEmptyOrPlaceholder else {
            return nil
        }
        if isSlashClearCommand(parsed.tail, for: agent) {
            return parsed.tail
        }
        let typed = parsed.tail
        if typed.hasPrefix("/"), !typed.contains(" "), typed.count >= 2 {
            let loweredTyped = typed.lowercased()
            let maxRow = min(cleanLines.count, composerRow + 11)
            let selectionMarkers = ["❯ ", "› ", "▶ ", "→ ", "> "]
            for rowIdx in (composerRow + 1)..<maxRow {
                var row = cleanLines[rowIdx].trimmingCharacters(in: .whitespaces)
                for border in ["│", "┃", "|"] {
                    if row.hasPrefix(border) {
                        row = String(row.dropFirst()).trimmingCharacters(in: .whitespaces)
                    }
                    if row.hasSuffix(border) {
                        row = String(row.dropLast()).trimmingCharacters(in: .whitespaces)
                    }
                }
                for marker in selectionMarkers where row.hasPrefix(marker) {
                    let rest = String(row.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                    if let cmd = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init),
                       cmd.lowercased().hasPrefix(loweredTyped),
                       isSlashClearCommand(cmd, for: agent) {
                        return cmd
                    }
                }
            }
        }
        return nil
    }

    public static func submittedSlashClearCommand(
        fromInputBytes data: Data,
        viewportSnapshot: TerminalViewportCursorSnapshot?,
        agent: CodingAgent?
    ) -> String? {
        if isBareEnterSubmissionBytes(data) {
            return composerClearCommandTail(in: viewportSnapshot, agent: agent)
        }
        guard var raw = String(data: data, encoding: .utf8), !raw.isEmpty else {
            return nil
        }
        raw = raw
            .replacingOccurrences(of: "\u{1b}[200~", with: "")
            .replacingOccurrences(of: "\u{1b}[201~", with: "")
        guard !raw.contains("\u{1b}"), raw.hasSuffix("\r") || raw.hasSuffix("\n") else {
            return nil
        }
        while raw.last == "\r" || raw.last == "\n" {
            raw.removeLast()
        }
        guard !raw.contains("\r"), !raw.contains("\n") else {
            return nil
        }
        let candidate = raw.trimmingCharacters(in: .whitespaces)
        return isSlashClearCommand(candidate, for: agent) ? candidate : nil
    }

    private static let slashCommandErrorPhrases: [String] = [
        "unknown command",
        "unknown slash command",
        "unknown skill",
        "unrecognized command",
        "invalid command",
        "command not found",
        "not a valid command",
    ]

    public static func containsSlashCommandError(in lines: [String]) -> Bool {
        let recentNonEmpty = lines.lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(15)
        for line in recentNonEmpty {
            let lower = line.lowercased()
            if slashCommandErrorPhrases.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static let clearConfirmationPhrases: [String] = [
        "conversation cleared",
        "session cleared",
        "chat cleared",
        "context cleared",
        "(no content)",
        "started a new conversation",
        "started a new session",
        "new conversation",
        "new session",
    ]

    private static func hasSubmittedOutputBelow(row: Int, in cleanLines: [String]) -> Bool {
        guard row + 1 < cleanLines.count else { return false }
        for idx in (row + 1)..<cleanLines.count {
            let trimmed = cleanLines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isHorizontalBorderLine(cleanLines[idx]) {
                continue
            }
            if trimmed.hasPrefix("⎿")
                || trimmed.hasPrefix("⏺")
                || trimmed.hasPrefix("●")
                || trimmed.hasPrefix("✻")
                || trimmed.hasPrefix("└ ")
                || trimmed.hasPrefix("├ ") {
                return true
            }
            let lower = trimmed.lowercased()
            if clearConfirmationPhrases.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    public static func clearConfirmationBannerLineCount(in lines: [String]) -> Int {
        let recentNonEmpty = lines.lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(20)
        var count = 0
        for line in recentNonEmpty {
            let lower = line.lowercased()
            if clearConfirmationPhrases.contains(where: { lower.contains($0) })
                || matchesRegex(line, startupBannerHeadlineRegex) {
                count += 1
            }
        }
        return count
    }

    public static func containsClearConfirmationBanner(in lines: [String]) -> Bool {
        clearConfirmationBannerLineCount(in: lines) > 0
    }

    /// True when one of the trailing non-empty lines itself is a clear/new-session confirmation banner
    /// (excluding stale historical `(no content)` lines buried above newer conversation turns/tool output).
    public static func hasTrailingClearConfirmationBanner(in lines: [String], tailLimit: Int = 3) -> Bool {
        let trailing = lines.lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(max(1, tailLimit))
        for line in trailing {
            let lower = line.lowercased()
            if clearConfirmationPhrases.contains(where: { lower.contains($0) })
                || matchesRegex(line, startupBannerHeadlineRegex) {
                return true
            }
        }
        return false
    }

    public static func containsSlashResumePrompt(in lines: [String]) -> Bool {
        var inCodeFence = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            guard !inCodeFence, !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            if line.hasPrefix("> ") || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                if isSlashResumeCommand(rest) {
                    return true
                }
            }
        }
        return false
    }

    public static func isInteractiveResumePickerScreen(_ lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }
        let tail = lines.suffix(45)
        var hasPickerHeader = false
        var hasResumeFooterVerb = false
        var hasCancelOrNavHint = false
        var hasSearchHint = false
        var numberedOrChoiceCount = 0

        for line in tail {
            var clean = line.trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            if let first = clean.first, first == "│" || first == "┃" {
                clean = String(clean.dropFirst()).trimmingCharacters(in: .whitespaces)
                if let last = clean.last, last == "│" || last == "┃" {
                    clean = String(clean.dropLast()).trimmingCharacters(in: .whitespaces)
                }
            }
            let lower = clean.lowercased()
            if lower.hasPrefix("resume session")
                || lower.hasPrefix("resume a previous session")
                || lower.hasPrefix("select a session")
                || lower.hasPrefix("select a conversation")
                || lower.hasPrefix("choose a session") {
                hasPickerHeader = true
            }
            if lower.contains("enter to resume")
                || lower.contains("enter to select")
                || lower.contains("to resume") {
                hasResumeFooterVerb = true
            }
            if lower.contains("esc to cancel")
                || lower.contains("esc to exit")
                || lower.contains("esc to close")
                || lower.contains("↑/↓")
                || lower.contains("up/down") {
                hasCancelOrNavHint = true
            }
            if lower.contains("type to search") || lower.contains("type to filter") {
                hasSearchHint = true
            }
            let strippedCursor = (clean.hasPrefix("❯ ") || clean.hasPrefix("> ") || clean.hasPrefix("› "))
                ? String(clean.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                : clean
            if matchesRegex(strippedCursor, numberedMenuPrefixRegex) || clean.hasPrefix("❯ ") {
                numberedOrChoiceCount += 1
            }
        }

        if hasPickerHeader && (hasResumeFooterVerb || hasCancelOrNavHint || hasSearchHint || numberedOrChoiceCount >= 1) {
            return true
        }
        if hasResumeFooterVerb && (hasCancelOrNavHint || hasSearchHint) {
            return true
        }
        return false
    }

    public static func topLevelUserPromptIndices(in lines: [String]) -> [Int] {
        var inCodeFence = false
        var indices: [Int] = []
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            guard !inCodeFence, !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            if line.hasPrefix("> ") || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty,
                   !isNumberedMenuChoice(in: lines, at: idx),
                   !isSlashResumeCommand(rest) {
                    indices.append(idx)
                }
            }
        }
        return indices
    }

    public static func countTopLevelUserPrompts(in lines: [String]) -> Int {
        topLevelUserPromptIndices(in: lines).count
    }

    public static func lastTopLevelUserPromptIndex(in lines: [String]) -> Int? {
        topLevelUserPromptIndices(in: lines).last
    }

    /// Splits cleaned terminal window lines into sequential segments at Agent reply / tool-call / user-prompt boundaries,
    /// and automatically paginates any segment exceeding `maxCharacters` into continuation chunks.
    public static func segment(
        lines: [String],
        maxCharacters: Int = defaultMaxSegmentCharacters,
        usesRecordBulletHint: Bool = false
    ) -> [String] {
        segmentWithLineRanges(
            lines: lines,
            maxCharacters: maxCharacters,
            usesRecordBulletHint: usesRecordBulletHint
        ).map(\.text)
    }

    public static func segmentWithLineRanges(
        lines: [String],
        maxCharacters: Int = defaultMaxSegmentCharacters,
        usesRecordBulletHint: Bool = false
    ) -> [SegmentSlice] {
        _ = usesRecordBulletHint
        return FeishuOutputClassifier.segmentForFeishuCards(
            lines: lines,
            maxCharacters: maxCharacters
        )
    }

    /// Deterministically splits long segment text at paragraph/line boundaries inspecting only `prefix(maxCharacters)`,
    /// so earlier pages stay 100% immutable while the active tail continues streaming.
    public static func paginateDeterministically(_ text: String, maxCharacters: Int) -> [String] {
        let safeMax = max(1, maxCharacters)
        @inline(__always)
        func isNewlineChar(_ ch: Character) -> Bool {
            ch == "\n" || ch == "\r" || ch == "\r\n" || ch.unicodeScalars.allSatisfy { CharacterSet.newlines.contains($0) }
        }

        var start = text.startIndex
        var end = text.endIndex
        while start < end && isNewlineChar(text[start]) {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if isNewlineChar(text[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard start < end else { return [] }
        guard let initialLimit = text.index(start, offsetBy: safeMax, limitedBy: end),
              initialLimit < end else {
            return [String(text[start..<end])]
        }

        var pages: [String] = []
        let paragraphFloor = max(1, (safeMax * 6) / 10)
        let lineFloor = max(1, safeMax / 2)
        var cursor = start

        while let windowEnd = text.index(cursor, offsetBy: safeMax, limitedBy: end), windowEnd < end {
            let window = text[cursor..<windowEnd]
            var chosenSplit: String.Index?

            if let paraFloorIdx = text.index(cursor, offsetBy: paragraphFloor, limitedBy: windowEnd),
               let paraRange = window.range(of: "\n\n", options: .backwards),
               paraRange.lowerBound >= paraFloorIdx {
                chosenSplit = paraRange.lowerBound
            }
            if chosenSplit == nil,
               let lineFloorIdx = text.index(cursor, offsetBy: lineFloor, limitedBy: windowEnd),
               let nlIdx = window.lastIndex(of: "\n"),
               nlIdx >= lineFloorIdx {
                chosenSplit = nlIdx
            }

            let splitIdx = chosenSplit ?? windowEnd
            var headEnd = splitIdx
            while headEnd > cursor {
                let prev = text.index(before: headEnd)
                if isNewlineChar(text[prev]) {
                    headEnd = prev
                } else {
                    break
                }
            }
            if cursor < headEnd {
                pages.append(String(text[cursor..<headEnd]))
            }

            cursor = splitIdx
            while cursor < end && isNewlineChar(text[cursor]) {
                cursor = text.index(after: cursor)
            }
        }

        if cursor < end {
            pages.append(String(text[cursor..<end]))
        }
        return pages
    }

    private static func classifyBlockStart(line: String, usesRecordBullet: Bool) -> BlockStarterKind {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .continuation }

        // Transient spinner lines attach without triggering segment splits.
        if let first = trimmed.unicodeScalars.first {
            let spinners = CharacterSet(charactersIn: "✻✳")
            if spinners.contains(first) || isBrailleSpinnerStatusLine(trimmed) {
                return .continuation
            }
        }

        // Unindented user prompt (`> ...`, `❯ ...`, `› ...`), excluding numbered menu options (`❯ 1. Yes`).
        if !line.hasPrefix(" ") && !line.hasPrefix("\t"),
           line.hasPrefix("> ") || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
            let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty,
               !matchesRegex(rest, numberedMenuPrefixRegex) {
                return .userPrompt
            }
        }

        // Claude Code / Antigravity top-level `⏺` or `●` marker at column 0.
        if line.hasPrefix("⏺") || line.hasPrefix("●") {
            let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return .continuation }
            if matchesRegex(rest, thinkingHeaderRegex) {
                return .continuation
            }
            if isToolHeaderBody(rest) {
                return .tool
            }
            return .narrative
        }

        // Codex top-level markers (used when `⏺`/`●` is absent).
        if !usesRecordBullet {
            if line.hasPrefix("• ") {
                let rest = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                guard !rest.isEmpty else { return .continuation }
                if matchesRegex(rest, codexToolBulletRegex) {
                    return .tool
                }
                return .narrative
            }
            if line.hasPrefix("⚙ ") || line.hasPrefix("🔧 ") {
                return .tool
            }
            if line.hasPrefix("→"), matchesRegex(line, arrowToolRegex) {
                return .tool
            }
        }

        return .continuation
    }

    public static func isToolHeaderBody(_ rest: String) -> Bool {
        if matchesRegex(rest, toolCallParensRegex) {
            return true
        }
        return matchesRegex(rest, toolKeywordRegex)
    }

    private static func stripBottomIdleChrome(_ lines: inout [String]) {
        guard !lines.isEmpty else { return }

        func popTrailingBlanks(_ arr: inout [String]) {
            while arr.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                arr.removeLast()
            }
        }

        var candidate = lines
        popTrailingBlanks(&candidate)

        // Cursor CLI docks the workspace path (with optional ` · <git-branch>`) under its model/status row.
        var strippedCursorFooter = false
        if let last = candidate.last, isBareWorkspacePathLine(last) {
            let nonEmptyAboveIndices = candidate.dropLast().indices.filter {
                !candidate[$0].trimmingCharacters(in: .whitespaces).isEmpty
            }
            if let aboveIdx = nonEmptyAboveIndices.last {
                let above = candidate[aboveIdx]
                if isAgentStatusLine(above) {
                    candidate.removeLast()
                    popTrailingBlanks(&candidate)
                    strippedCursorFooter = true
                } else if isCursorAllowlistModelLine(above),
                          hasCursorComposerAbove(in: candidate, before: aboveIdx) {
                    candidate.removeSubrange(aboveIdx..<candidate.count)
                    popTrailingBlanks(&candidate)
                    strippedCursorFooter = true
                }
            }
        }

        // 1. Strip trailing TUI status/shortcut/context hint lines (`? for shortcuts`, `Context 2% used`, etc., up to 4)
        //    and any number of background-task rows docked under the composer (`● [00:23:45] 1m 30s timer running`).
        var hintsRemoved = 0
        var bottomRowsRemoved = 0
        while let last = candidate.last,
              isBackgroundTaskStatusRow(last) || (hintsRemoved < 4 && isBottomFooterHintLine(last)) {
            if isAgentStatusLine(last) || isCursorTaskCountRow(last) {
                strippedCursorFooter = true
            }
            if !isBackgroundTaskStatusRow(last) {
                hintsRemoved += 1
            }
            candidate.removeLast()
            bottomRowsRemoved += 1
            popTrailingBlanks(&candidate)
        }

        // A list open under the composer (agy's `/model` picker, slash typeahead) goes with the composer.
        if let last = candidate.indices.last, let cutStart = composerPickerCutStart(in: candidate, tail: last) {
            candidate.removeSubrange(cutStart..<candidate.count)
            popTrailingBlanks(&candidate)
            lines = candidate
            return
        }

        // 2. Strip trailing TUI prompt composer (`─────` + `>` + `─────`, `╭───╮` + `│ > ... │` + `╰───╯`,
        //    including an active single/multi-line draft inside a bordered bottom composer box, or
        //    borderless idle docked composer such as Codex's `› Ask Codex to do anything` and Cursor's `→ ...`).
        var strippedComposer = false
        if !candidate.isEmpty {
            let tail = candidate.count - 1
            if let cutStart = bottomComposerBoxCutStart(
                in: candidate,
                tail: tail,
                hintsRemoved: bottomRowsRemoved,
                allowBorderlessArrowDraft: strippedCursorFooter
            ) {
                candidate.removeSubrange(cutStart..<candidate.count)
                popTrailingBlanks(&candidate)
                strippedComposer = true
            }
        }

        // 3. Strip Cursor CLI's live `topStatus` spinner row (`⠠⠛ Running  174.01k tokens`, `⠘⠣ Working`,
        //    `⠀⠞ Thinking`, …) and its attached `Tip: ...` line sitting right above the composer.
        if strippedComposer || strippedCursorFooter {
            if let last = candidate.last, isCursorTipLine(last) {
                let prevNonEmpty = candidate.dropLast().last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                if let prevNonEmpty, CursorActivityProbe.isSpinnerStatusLine(prevNonEmpty.trimmingCharacters(in: .whitespaces)) {
                    candidate.removeLast()
                    popTrailingBlanks(&candidate)
                }
            }
        }
        while let last = candidate.last,
              CursorActivityProbe.isSpinnerStatusLine(last.trimmingCharacters(in: .whitespaces)) {
            candidate.removeLast()
            popTrailingBlanks(&candidate)
        }

        lines = candidate
    }

    /// Rows an agent docks under its composer (agy's background tasks, Cursor's task count).
    public static func isBackgroundTaskStatusRow(_ line: String) -> Bool {
        CompiledScreenChrome.shared.isDockedRow(line.trimmingCharacters(in: .whitespaces))
    }

    /// An agent's status row under its composer (Cursor's model, context and approval mode).
    public static func isAgentStatusLine(_ line: String) -> Bool {
        CompiledScreenChrome.shared.isStatusLine(line.trimmingCharacters(in: .whitespaces))
    }

    public static func isBareWorkspacePathLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed == "~" else { return false }
        if !trimmed.contains(" ") { return true }
        // Cursor CLI appends ` · <git-branch>` after the workspace path inside git repositories.
        if let sep = trimmed.range(of: " · ") {
            let pathPart = trimmed[..<sep.lowerBound]
            let branchPart = trimmed[sep.upperBound...].trimmingCharacters(in: .whitespaces)
            return !pathPart.contains(" ") && !branchPart.isEmpty && branchPart.count <= 120
        }
        return false
    }

    public static func isCursorTaskCountRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.range(of: #"^\d+\s+tasks?$"#, options: .regularExpression) != nil
    }

    public static func isCursorTipLine(_ line: String) -> Bool {
        matchesRegex(line.trimmingCharacters(in: .whitespaces), cursorWelcomeTipRegex)
    }

    public static func isCursorAllowlistModelLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 80,
              !trimmed.contains(". "), !trimmed.contains("。"),
              !trimmed.hasPrefix("→"), !trimmed.hasPrefix(">"), !trimmed.hasPrefix("$") else {
            return false
        }
        return true
    }

    public static func hasCursorComposerAbove(in lines: [String], before index: Int) -> Bool {
        var probe = index - 1
        var checked = 0
        while probe >= 0 && checked < 3 {
            let trimmed = lines[probe].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { probe -= 1; continue }
            if isCursorTaskCountRow(trimmed) { probe -= 1; checked += 1; continue }
            return trimmed.hasPrefix("→") && (trimmed.count == 1 || trimmed.dropFirst().first?.isWhitespace == true)
        }
        return false
    }

    /// Identifies the start index of a trailing bottom composer box ending at `tail` (after trailing
    /// blanks and footer hints have been skipped):
    /// - Bordered boxes (`────` / `╭───╮` ... `────` / `╰───╯`) are stripped for both empty/placeholder
    ///   and actively-typed single/multi-line drafts because submitted prompts never sit inside the bottom
    ///   composer box with no output below them.
    /// - Borderless lines are stripped only when empty/placeholder (`isEmptyPromptBoxLine`) unless cursor
    ///   geometry already caught an active borderless draft or a Cursor footer sat directly below `→ ...`.
    public static func bottomComposerBoxCutStart(
        in lines: [String],
        tail: Int,
        hintsRemoved: Int,
        allowBorderlessArrowDraft: Bool = false
    ) -> Int? {
        guard tail >= 0 && tail < lines.count else { return nil }
        var probe = tail
        var consumedBottomRule = false
        if isHorizontalBorderLine(lines[probe]) {
            consumedBottomRule = true
            probe -= 1
            while probe >= 0 && lines[probe].trimmingCharacters(in: .whitespaces).isEmpty {
                probe -= 1
            }
        }

        if probe >= 0 && isEmptyPromptBoxLine(lines[probe]) {
            var cutStart = probe
            var topProbe = probe - 1
            while topProbe >= 0 && lines[topProbe].trimmingCharacters(in: .whitespaces).isEmpty {
                topProbe -= 1
            }
            if topProbe >= 0 && isHorizontalBorderLine(lines[topProbe]) {
                cutStart = topProbe
            }
            return cutStart
        }

        // Borderless Cursor CLI `→ ...` composer holding an active single-line or wrapped multi-line
        // draft directly above Cursor's own model/approval footer (Ink hides the VT cursor, so cursor
        // geometry cannot catch it).
        if !consumedBottomRule && allowBorderlessArrowDraft && probe >= 0 {
            let floor = max(0, probe - 6)
            var scan = probe
            var nonBlankInner: [String] = []
            while scan >= floor {
                let raw = lines[scan]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    scan -= 1
                    continue
                }
                if trimmed.hasPrefix("→"),
                   (trimmed.count == 1 || trimmed.dropFirst().first?.isWhitespace == true),
                   !matchesRegex(trimmed, arrowToolRegex) {
                    let afterArrow = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                    let lowerAfter = afterArrow.lowercased()
                    let isCursorWaitingPrompt = lowerAfter.contains("answer questions (enter")
                        || lowerAfter.contains("waiting for decision (y/n/p)")
                        || lowerAfter.contains("approve mode switch (y/n)")
                        || lowerAfter.contains("tell the agent what to do instead")
                        || lowerAfter.contains("describe how to revise the plan")
                        || lowerAfter.contains("edit the image prompt, then press enter")
                    if !isCursorWaitingPrompt,
                       !isInteractivePromptLine(trimmed: afterArrow),
                       nonBlankInner.allSatisfy({ isDraftContinuationLine($0) }) {
                        return scan
                    }
                    break
                }
                guard isDraftContinuationLine(raw) else { break }
                nonBlankInner.append(raw)
                scan -= 1
            }
        }

        // Bordered bottom composer containing a typed draft (single-line or wrapped multi-line):
        if consumedBottomRule && probe >= 0 {
            let floor = max(0, probe - 6)
            var scan = probe
            var nonBlankInner: [String] = []
            while scan >= floor {
                let raw = lines[scan]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    scan -= 1
                    continue
                }
                if isHorizontalBorderLine(raw) {
                    if !nonBlankInner.isEmpty {
                        let innerOrdered = Array(nonBlankInner.reversed())
                        if parsePromptComposerLine(innerOrdered[0]) != nil,
                           innerOrdered.dropFirst().allSatisfy({ isDraftContinuationLine($0) }) {
                            return scan
                        }
                    }
                    break
                }
                nonBlankInner.append(raw)
                scan -= 1
            }
        }

        if consumedBottomRule && hintsRemoved > 0 {
            // Rule sat directly above `? for shortcuts` with no content below it.
            return tail
        }
        return nil
    }

    /// Start of a panel the agent opened under its composer and closed with a key-hint row at `tail`
    /// (agy's slash-command panels such as `/model`, `/config` or `/changelog`, and the slash
    /// typeahead), together with the composer box above it. Requires a bordered composer row
    /// directly above the panel and no approval question inside it, so permission menus still
    /// reach the card.
    public static func composerPickerCutStart(in lines: [String], tail: Int) -> Int? {
        guard tail >= 0, tail < lines.count,
              CompiledScreenChrome.shared.isComposerPickerHint(lines[tail].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        func previousNonBlank(before index: Int) -> Int? {
            var probe = index - 1
            while probe >= 0 && lines[probe].trimmingCharacters(in: .whitespaces).isEmpty {
                probe -= 1
            }
            return probe >= 0 ? probe : nil
        }
        var probe = tail - 1
        // Hint rows can stack (`Keyboard: …` over `esc Go back / Clear search`); a hint above the
        // panel's content belongs to another panel, so stop there.
        var inHintRows = true
        while probe >= 0 {
            let trimmed = lines[probe].trimmingCharacters(in: .whitespaces)
            if isInteractivePromptLine(trimmed: trimmed) {
                return nil
            }
            if CompiledScreenChrome.shared.isComposerPickerHint(trimmed) {
                guard inHintRows else { return nil }
                probe -= 1
                continue
            }
            if !trimmed.isEmpty {
                inHintRows = false
            }
            // The picker's own rules (under `Search:`) are not the composer: keep looking up. The
            // composer's top rule may be gone with a promo box removed above it.
            if isHorizontalBorderLine(lines[probe]),
               let row = previousNonBlank(before: probe), parsePromptComposerLine(lines[row]) != nil {
                if let top = previousNonBlank(before: row), isHorizontalBorderLine(lines[top]) {
                    return top
                }
                return row
            }
            probe -= 1
        }
        return nil
    }

    private static let horizontalBorderChars = CharacterSet(charactersIn: "─━═┄┈╴╶╭╮╰╯┌┐└┘├┤┬┴┼-")

    public static func isHorizontalBorderLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 12 else { return false }
        return trimmed.unicodeScalars.allSatisfy { horizontalBorderChars.contains($0) }
    }

    public static func isEmptyPromptBoxLine(_ line: String) -> Bool {
        var inner = line.trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return false }
        for border in ["│", "┃", "|"] {
            if inner.hasPrefix(border) {
                inner = String(inner.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if inner.hasSuffix(border) {
                inner = String(inner.dropLast()).trimmingCharacters(in: .whitespaces)
            }
        }
        inner = CompiledScreenChrome.shared.strippingTrailingHint(inner)
        guard let first = inner.first,
              first == ">" || first == "❯" || first == "›" || CompiledScreenChrome.shared.composerGlyphs.contains(first) else {
            return false
        }
        let afterGlyph = String(inner.dropFirst())
        if afterGlyph.trimmingCharacters(in: .whitespaces).isEmpty {
            return true
        }
        // Require whitespace after the prompt glyph so logos like `>_ OpenAI Codex` are never matched.
        guard afterGlyph.first?.isWhitespace == true else {
            return false
        }
        let placeholder = afterGlyph.trimmingCharacters(in: .whitespaces).lowercased()
        return isComposerPlaceholder(placeholder)
    }

    public static func isBottomFooterHintLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 320 else { return false }
        if trimmed.hasPrefix("⏺") || trimmed.hasPrefix("●") || trimmed.hasPrefix("•") {
            return false
        }
        if trimmed.hasPrefix("> ") || trimmed.hasPrefix("❯ ") || trimmed.hasPrefix("› ") {
            return false
        }
        let lower = trimmed.lowercased()
        if lower.contains("← for agents") || lower.contains("f2 to view")
            || CompiledScreenChrome.shared.footerHints.contains(where: lower.contains) {
            return true
        }
        if isAgentStatusLine(trimmed) {
            return true
        }
        if lower.hasPrefix("esc to cancel")
            || lower.hasPrefix("esc to interrupt")
            || lower.contains("· esc to interrupt")
            || lower.contains("ctrl+c to exit") {
            return true
        }
        if lower.contains("context") {
            if matchesRegex(lower, contextUsedLeftRegex1) || matchesRegex(lower, contextUsedLeftRegex2) {
                return true
            }
            if lower.contains("context left") && (lower.contains("%") || lower.contains("tokens")) {
                return true
            }
        }
        if trimmed.components(separatedBy: " · ").count >= 3
            && (trimmed.contains("~/") || lower.contains("context ")) {
            return true
        }
        if trimmed.hasPrefix("⏵⏵") || trimmed.hasPrefix("⏸") {
            return true
        }
        if lower.contains("shift+tab to") && (lower.contains("plan") || lower.contains("accept") || lower.contains("mode")) {
            return true
        }
        return false
    }
}

/// Tracks incremental terminal window lines for one bound Agent pane across ticks,
/// handling both Primary Screen scrollback and Alternate Screen scrolling as well as in-place TUI redraws.
public struct FeishuTerminalStreamBuffer: Sendable {
    public private(set) var archivedLines: [String] = []
    public private(set) var lastScreenLines: [String] = []
    public private(set) var baselineLines: [String] = []
    public var segmentCardIDs: [String] = []
    public var lastSentPayloadByCardID: [String: String] = [:]
    public var sealedCardIDs: Set<String> = []
    public private(set) var compactedSegmentCount: Int = 0
    public private(set) var hasObservedRecordBullet: Bool = false
    public private(set) var lastDeltaStartInFull: Int = 0
    public private(set) var didReplaceTopOriginWithoutScrollShift: Bool = false
    public private(set) var didResetOnLastIngest: Bool = false

    private var baselineRevision: UInt64 = 0
    private var failedRecoveryBaselineRevision: UInt64?
    private var failedRecoveryArchivedCount: Int = 0

    private static let maxArchivedLines = 16_000
    public static let sha256Prefix = "sha256:"
    private static let hexDigits: [Character] = Array("0123456789abcdef")

    public init() {}

    /// Compact 71-byte SHA-256 signature (`"sha256:<64 lowercase hex>"`) used for sealed cards
    /// in `lastSentPayloadByCardID` and persisted `FeishuTopicBinding.lastSignature`.
    public static func compactPayloadHash(for rawPayload: String) -> String {
        let digest = SHA256.hash(data: Data(rawPayload.utf8))
        var out = String()
        out.reserveCapacity(71)
        out.append(sha256Prefix)
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return out
    }

    /// Records the last sent payload for `cardID`. Sealed cards store only a 71-byte SHA-256 hash;
    /// only the single active unsealed tail card retains raw payload text in memory.
    public mutating func recordSentPayload(_ rawPayload: String, forCardID cardID: String, isSealed: Bool) {
        if isSealed {
            sealedCardIDs.insert(cardID)
            lastSentPayloadByCardID[cardID] = rawPayload.hasPrefix(Self.sha256Prefix)
                ? rawPayload
                : Self.compactPayloadHash(for: rawPayload)
        } else {
            for (existingID, existingValue) in lastSentPayloadByCardID
                where existingID != cardID && sealedCardIDs.contains(existingID) {
                if !existingValue.hasPrefix(Self.sha256Prefix) {
                    lastSentPayloadByCardID[existingID] = Self.compactPayloadHash(for: existingValue)
                }
            }
            lastSentPayloadByCardID[cardID] = rawPayload
        }
    }

    /// Puts `newCardID` in the place of `oldCardID`, a card that was sent again as a new message.
    public mutating func replaceCardID(_ oldCardID: String, with newCardID: String) {
        guard let index = segmentCardIDs.firstIndex(of: oldCardID) else { return }
        segmentCardIDs[index] = newCardID
        if let payload = lastSentPayloadByCardID.removeValue(forKey: oldCardID) {
            lastSentPayloadByCardID[newCardID] = payload
        }
        if sealedCardIDs.remove(oldCardID) != nil {
            sealedCardIDs.insert(newCardID)
        }
    }

    /// Marks `cardID` as sealed and compacts any retained raw payload string to its 71-byte hash.
    public mutating func sealCard(_ cardID: String) {
        sealedCardIDs.insert(cardID)
        if let existing = lastSentPayloadByCardID[cardID], !existing.hasPrefix(Self.sha256Prefix) {
            lastSentPayloadByCardID[cardID] = Self.compactPayloadHash(for: existing)
        }
    }

    /// Gives up on `cardID`, a card Feishu no longer lets us update. The last card is dropped, so
    /// its segment is sent again in full as a new card. A card with others after it is sealed
    /// instead: it keeps its place and what it last showed, and is not patched again.
    public mutating func abandonCard(_ cardID: String) {
        guard let index = segmentCardIDs.firstIndex(of: cardID) else { return }
        guard index == segmentCardIDs.count - 1 else {
            sealCard(cardID)
            return
        }
        segmentCardIDs.removeLast()
        lastSentPayloadByCardID.removeValue(forKey: cardID)
        sealedCardIDs.remove(cardID)
    }

    /// Zero-copy concatenated view over `archived + screen` so `ingest` never allocates a full
    /// `archivedLines + lastScreenLines` array on every tick.
    private struct VirtualLineList {
        let archived: [String]
        let screen: [String]

        var count: Int { archived.count + screen.count }

        subscript(index: Int) -> String {
            index < archived.count ? archived[index] : screen[index - archived.count]
        }

        func slice(_ range: Range<Int>) -> [String] {
            let lower = range.lowerBound
            let upper = range.upperBound
            guard lower < upper else { return [] }
            let archCount = archived.count
            if lower >= archCount {
                let sLower = lower - archCount
                let sUpper = upper - archCount
                if sLower == 0 && sUpper == screen.count {
                    return screen
                }
                return Array(screen[sLower..<sUpper])
            }
            if upper <= archCount {
                if lower == 0 && upper == archCount {
                    return archived
                }
                return Array(archived[lower..<upper])
            }
            var out: [String] = []
            out.reserveCapacity(upper - lower)
            out.append(contentsOf: archived[lower..<archCount])
            out.append(contentsOf: screen[0..<(upper - archCount)])
            return out
        }

        func matches(_ lhs: ArraySlice<String>, startingAt start: Int) -> Bool {
            var idx = start
            for line in lhs {
                if self[idx] != line { return false }
                idx += 1
            }
            return true
        }
    }

    private mutating func invalidateBaselineTracking() {
        baselineRevision &+= 1
        failedRecoveryBaselineRevision = nil
    }

    /// Initializes the stream buffer when an Agent pane is first bound so pre-existing history
    /// only displays the latest active segment (or suppresses history completely when resuming) rather than flooding historical cards.
    public mutating func initializeOnBind(cleanLines: [String], initialCardID: String?, suppressHistoricalReplay: Bool = false) {
        archivedLines = []
        lastScreenLines = cleanLines
        sealedCardIDs = []
        compactedSegmentCount = 0
        hasObservedRecordBullet = false
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        let slices = FeishuTerminalOutputSegmenter.segmentWithLineRanges(lines: cleanLines)
        if suppressHistoricalReplay
            || FeishuTerminalOutputSegmenter.isInteractiveResumePickerScreen(cleanLines)
            || FeishuTerminalOutputSegmenter.countTopLevelUserPrompts(in: cleanLines) >= 2 {
            baselineLines = cleanLines
            lastDeltaStartInFull = cleanLines.count
        } else if slices.count > 1, let lastSlice = slices.last {
            baselineLines = Array(cleanLines[..<lastSlice.startLine])
            lastDeltaStartInFull = lastSlice.startLine
        } else {
            baselineLines = []
            lastDeltaStartInFull = 0
        }
        invalidateBaselineTracking()
        segmentCardIDs = initialCardID.map { [$0] } ?? []
        lastSentPayloadByCardID = [:]
    }

    /// Resets the baseline right before delivering a new user prompt from Feishu so all subsequent
    /// terminal output streams into fresh reply card(s) chronologically below the user's message.
    public mutating func resetForNewTurn(currentCleanLines: [String], freshCardID: String?) {
        archivedLines = []
        lastScreenLines = currentCleanLines
        baselineLines = currentCleanLines
        segmentCardIDs = freshCardID.map { [$0] } ?? []
        lastSentPayloadByCardID = [:]
        sealedCardIDs = []
        compactedSegmentCount = 0
        hasObservedRecordBullet = false
        lastDeltaStartInFull = currentCleanLines.count
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        invalidateBaselineTracking()
    }

    /// Re-baselines to all currently visible/captured history (used on `/resume`, session switches, or unsolicited bulk dumps)
    /// so previously recorded turns are never posted to Feishu and subsequent new turns start clean.
    public mutating func rebaselineToCurrentHistory(cleanLines: [String]) {
        archivedLines = []
        lastScreenLines = cleanLines
        baselineLines = cleanLines
        segmentCardIDs = []
        lastSentPayloadByCardID = [:]
        sealedCardIDs = []
        compactedSegmentCount = 0
        hasObservedRecordBullet = false
        lastDeltaStartInFull = cleanLines.count
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        invalidateBaselineTracking()
    }

    /// Transitions the initial unsealed card (created from the pre-transcript startup screen) to the
    /// authoritative Track A transcript stream without leaving orphaned screen lines in `baselineLines`.
    public mutating func transitionInitialUnsealedCardToTrackA() {
        guard sealedCardIDs.isEmpty, segmentCardIDs.count <= 1 else { return }
        archivedLines = []
        lastScreenLines = []
        baselineLines = []
        lastDeltaStartInFull = 0
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        invalidateBaselineTracking()
    }

    /// Re-baselines the buffer to a historical prefix (for example earlier turns already present in
    /// Track A on a revived session) while keeping any currently active card IDs intact.
    public mutating func rebaselinePrefixPreservingCards(_ prefixLines: [String]) {
        archivedLines = []
        lastScreenLines = prefixLines
        baselineLines = prefixLines
        lastDeltaStartInFull = prefixLines.count
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        invalidateBaselineTracking()
    }

    /// Compacts an already-sealed prefix of segment cards + baseline lines so long sessions stay O(1) active cards
    /// without re-slicing or re-patching earlier cards.
    public mutating func compactSealedPrefix(
        sealedCount: Int,
        nextGroupStartOffsetInDelta: Int,
        echoStrippedCount: Int,
        deltaLines: [String]
    ) {
        guard sealedCount > 0,
              sealedCount < segmentCardIDs.count,
              nextGroupStartOffsetInDelta > 0,
              nextGroupStartOffsetInDelta <= deltaLines.count else {
            return
        }
        if deltaLines[..<nextGroupStartOffsetInDelta].contains(where: { $0.hasPrefix("⏺") || $0.hasPrefix("●") }) {
            hasObservedRecordBullet = true
        }
        let fullCut = lastDeltaStartInFull + max(0, echoStrippedCount) + nextGroupStartOffsetInDelta
        let fullLines = VirtualLineList(archived: archivedLines, screen: lastScreenLines)
        guard fullCut <= fullLines.count else { return }

        baselineLines = fullLines.slice(0..<fullCut)
        let common = Self.longestCommonPrefix(baselineLines, archivedLines)
        if common > 0 {
            baselineLines.removeFirst(common)
            archivedLines.removeFirst(common)
        }
        invalidateBaselineTracking()
        for i in 0..<sealedCount {
            let cid = segmentCardIDs[i]
            lastSentPayloadByCardID.removeValue(forKey: cid)
            sealedCardIDs.remove(cid)
        }
        segmentCardIDs.removeFirst(sealedCount)
        compactedSegmentCount += sealedCount
    }

    /// Retires a leading prefix of already-sealed cards when the active classified segment count
    /// contracts inside the sealed prefix (for example after Track A step-cap trimming, scrollback
    /// eviction, or hiding tool/thinking blocks). When `nextGroupStartOffsetInDelta` is supplied,
    /// `baselineLines` advances to that boundary so any remaining active tail card stays aligned
    /// with the live tail segment.
    public mutating func retireLeadingSealedCards(
        sealedCount: Int,
        nextGroupStartOffsetInDelta: Int? = nil,
        echoStrippedCount: Int = 0,
        deltaLines: [String] = []
    ) {
        guard sealedCount > 0,
              sealedCount <= segmentCardIDs.count,
              (0..<sealedCount).allSatisfy({ sealedCardIDs.contains(segmentCardIDs[$0]) }) else {
            return
        }
        if let nextOffset = nextGroupStartOffsetInDelta,
           nextOffset > 0,
           nextOffset <= deltaLines.count {
            if deltaLines[..<nextOffset].contains(where: { $0.hasPrefix("⏺") || $0.hasPrefix("●") }) {
                hasObservedRecordBullet = true
            }
            let fullCut = lastDeltaStartInFull + max(0, echoStrippedCount) + nextOffset
            let fullLines = VirtualLineList(archived: archivedLines, screen: lastScreenLines)
            if fullCut <= fullLines.count {
                baselineLines = fullLines.slice(0..<fullCut)
                let common = Self.longestCommonPrefix(baselineLines, archivedLines)
                if common > 0 {
                    baselineLines.removeFirst(common)
                    archivedLines.removeFirst(common)
                }
                invalidateBaselineTracking()
            }
        }
        for i in 0..<sealedCount {
            let cid = segmentCardIDs[i]
            lastSentPayloadByCardID.removeValue(forKey: cid)
            sealedCardIDs.remove(cid)
        }
        segmentCardIDs.removeFirst(sealedCount)
        compactedSegmentCount += sealedCount
    }

    /// Retires all tracked segment cards while preserving the current baseline so upcoming output
    /// streams into brand-new card(s) without discarding unsent delta lines.
    public mutating func retireAllCardsKeepingBaseline() {
        segmentCardIDs = []
        lastSentPayloadByCardID = [:]
        sealedCardIDs = []
        compactedSegmentCount = 0
    }

    /// Retires all tracked segment cards and advances `baselineLines` to `nextOffset` inside the
    /// most recently ingested `deltaLines`, preserving any trailing unsent delta lines beyond
    /// `nextOffset` for brand-new card(s).
    public mutating func retireAllCardsAdvancingBaseline(
        toDeltaOffset nextOffset: Int,
        echoStrippedCount: Int,
        deltaLines: [String]
    ) {
        if nextOffset > 0, nextOffset <= deltaLines.count {
            if deltaLines[..<nextOffset].contains(where: { $0.hasPrefix("⏺") || $0.hasPrefix("●") }) {
                hasObservedRecordBullet = true
            }
            let fullCut = lastDeltaStartInFull + max(0, echoStrippedCount) + nextOffset
            let fullLines = VirtualLineList(archived: archivedLines, screen: lastScreenLines)
            if fullCut <= fullLines.count {
                baselineLines = fullLines.slice(0..<fullCut)
                let common = Self.longestCommonPrefix(baselineLines, archivedLines)
                if common > 0 {
                    baselineLines.removeFirst(common)
                    archivedLines.removeFirst(common)
                }
                invalidateBaselineTracking()
            }
        }
        segmentCardIDs = []
        lastSentPayloadByCardID = [:]
        sealedCardIDs = []
        compactedSegmentCount = 0
    }

    /// Ingests the latest cleaned terminal capture and returns the active turn's delta lines.
    public mutating func ingest(cleanLines: [String]) -> [String] {
        didReplaceTopOriginWithoutScrollShift = false
        didResetOnLastIngest = false
        let screenUnchanged = (lastScreenLines == cleanLines)
        if !screenUnchanged {
            failedRecoveryBaselineRevision = nil
        }

        if lastScreenLines.isEmpty {
            lastScreenLines = cleanLines
        } else if cleanLines.isEmpty {
            // Transient blank redraw; preserve archivedLines and update screen snapshot.
            lastScreenLines = []
        } else if screenUnchanged {
            // Identical frame: archivedLines & lastScreenLines remain unchanged.
        } else if !sharesTopOrigin(previous: lastScreenLines, current: cleanLines) {
            if let shift = detectScrollUpShift(previous: lastScreenLines, current: cleanLines), shift > 0 {
                archivedLines.append(contentsOf: lastScreenLines[..<shift])
                let common = Self.longestCommonPrefix(baselineLines, archivedLines)
                if common > 0 {
                    baselineLines.removeFirst(common)
                    archivedLines.removeFirst(common)
                    invalidateBaselineTracking()
                }
                if archivedLines.count > Self.maxArchivedLines {
                    let overflow = archivedLines.count - Self.maxArchivedLines
                    archivedLines.removeFirst(overflow)
                    if baselineLines.count >= overflow {
                        baselineLines.removeFirst(overflow)
                    } else {
                        baselineLines.removeAll()
                    }
                    invalidateBaselineTracking()
                }
            } else {
                didReplaceTopOriginWithoutScrollShift = true
                if cleanLines.count * 2 < lastScreenLines.count {
                    // Terminal was explicitly cleared/reset (`/clear` or `Reset Terminal`).
                    didResetOnLastIngest = true
                    archivedLines = []
                    baselineLines = []
                    sealedCardIDs = []
                    compactedSegmentCount = 0
                    hasObservedRecordBullet = false
                    invalidateBaselineTracking()
                    if segmentCardIDs.count > 1 {
                        segmentCardIDs = []
                        lastSentPayloadByCardID = [:]
                    }
                }
            }
            lastScreenLines = cleanLines
        } else {
            lastScreenLines = cleanLines
        }

        let fullLines = VirtualLineList(archived: archivedLines, screen: lastScreenLines)
        let lcp = Self.longestCommonPrefix(baselineLines, fullLines)
        var startIdx = lcp
        if lcp < baselineLines.count {
            let skipKnownFailedRecovery = screenUnchanged
                && failedRecoveryBaselineRevision == baselineRevision
                && failedRecoveryArchivedCount == archivedLines.count
            if !skipKnownFailedRecovery {
                if let recoveredEnd = Self.findRecoveredBaselineEnd(
                    baselineLines: baselineLines,
                    fullLines: fullLines,
                    minFullStart: lcp
                ) {
                    baselineLines = fullLines.slice(0..<recoveredEnd)
                    invalidateBaselineTracking()
                    startIdx = recoveredEnd
                } else {
                    failedRecoveryBaselineRevision = baselineRevision
                    failedRecoveryArchivedCount = archivedLines.count
                }
            }
        }
        guard startIdx < fullLines.count else {
            lastDeltaStartInFull = fullLines.count
            return []
        }
        while startIdx < fullLines.count && fullLines[startIdx].trimmingCharacters(in: .whitespaces).isEmpty {
            startIdx += 1
        }
        lastDeltaStartInFull = startIdx
        guard startIdx < fullLines.count else { return [] }
        return fullLines.slice(startIdx..<fullLines.count)
    }

    /// Recovers the baseline boundary inside `fullLines` when `longestCommonPrefix` stops early
    /// (for example because top-of-screen lines scrolled off or an earlier line mutated/collapsed in place),
    /// preventing historical turns from replaying into the active turn's Feishu card.
    private static func findRecoveredBaselineEnd(
        baselineLines: [String],
        fullLines: VirtualLineList,
        minFullStart: Int
    ) -> Int? {
        var trimmedEnd = baselineLines.count
        while trimmedEnd > 0 && baselineLines[trimmedEnd - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            trimmedEnd -= 1
        }
        guard trimmedEnd > 0, minFullStart < fullLines.count else { return nil }

        let maxTailTrim = trimmedEnd > 2 ? min(3, trimmedEnd - 2) : 0

        // Index positions in `fullLines[minFullStart...]` of only the up to 4 candidate anchor end lines
        // in one linear pass, turning repeated recovery scans from O(4 * 23 * 24 * N) into O(N).
        var positionsByTailLine: [String: [Int]] = [:]
        positionsByTailLine.reserveCapacity(maxTailTrim + 1)
        for tailTrim in 0...maxTailTrim {
            let endLine = baselineLines[trimmedEnd - tailTrim - 1]
            if positionsByTailLine[endLine] == nil {
                positionsByTailLine[endLine] = []
            }
        }
        for k in minFullStart..<fullLines.count {
            let line = fullLines[k]
            if positionsByTailLine[line] != nil {
                positionsByTailLine[line]?.append(k)
            }
        }

        // Precompute substantive line metrics once for the tail window of `baselineLines`.
        let tailWindowStart = max(0, trimmedEnd - maxTailTrim - 24)
        let tailWindowLen = trimmedEnd - tailWindowStart
        var isSubstantive = [Bool](repeating: false, count: tailWindowLen)
        var substantiveLen = [Int](repeating: 0, count: tailWindowLen)
        for offset in 0..<tailWindowLen {
            let trimmed = baselineLines[tailWindowStart + offset].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !FeishuTerminalOutputSegmenter.isHorizontalBorderLine(trimmed) {
                isSubstantive[offset] = true
                substantiveLen[offset] = trimmed.count
            }
        }

        for tailTrim in 0...maxTailTrim {
            let anchorEnd = trimmedEnd - tailTrim
            let maxAnchor = min(24, anchorEnd)
            let minAnchor = (tailTrim == 0 && trimmedEnd == 1) ? 1 : 2
            guard maxAnchor >= minAnchor else { continue }
            guard let endPositions = positionsByTailLine[baselineLines[anchorEnd - 1]],
                  !endPositions.isEmpty else {
                continue
            }

            // Build cumulative substantive counts for `sliceStart..<anchorEnd` in O(maxAnchor).
            var subCount = 0
            var subChars = 0
            for idx in (anchorEnd - maxAnchor)..<anchorEnd {
                let offset = idx - tailWindowStart
                if isSubstantive[offset] {
                    subCount += 1
                    subChars += substantiveLen[offset]
                }
            }

            for anchorLen in stride(from: maxAnchor, through: minAnchor, by: -1) {
                let sliceStart = anchorEnd - anchorLen
                if anchorLen < maxAnchor {
                    let droppedOffset = (sliceStart - 1) - tailWindowStart
                    if isSubstantive[droppedOffset] {
                        subCount -= 1
                        subChars -= substantiveLen[droppedOffset]
                    }
                }
                let isStrongAnchor = (minAnchor == 1 && subCount == 1 && subChars >= 24)
                    || (subCount >= 2 && subChars >= 20)
                guard isStrongAnchor, fullLines.count >= anchorLen else { continue }

                let anchorPrefix = baselineLines[sliceStart..<(anchorEnd - 1)]
                for k in endPositions {
                    let j = k - anchorLen + 1
                    guard j >= minFullStart else { continue }
                    if anchorPrefix.isEmpty || fullLines.matches(anchorPrefix, startingAt: j) {
                        var endIdx = j + anchorLen
                        var bIdx = anchorEnd
                        while bIdx < baselineLines.count && endIdx < fullLines.count && baselineLines[bIdx] == fullLines[endIdx] {
                            bIdx += 1
                            endIdx += 1
                        }
                        return endIdx
                    }
                }
            }
        }
        return nil
    }

    private static func longestCommonPrefix(_ lhs: [String], _ rhs: VirtualLineList) -> Int {
        let limit = min(lhs.count, rhs.count)
        var idx = 0
        while idx < limit && lhs[idx] == rhs[idx] {
            idx += 1
        }
        return idx
    }

    public static func longestCommonPrefix(_ lhs: [String], _ rhs: [String]) -> Int {
        let limit = min(lhs.count, rhs.count)
        var idx = 0
        while idx < limit && lhs[idx] == rhs[idx] {
            idx += 1
        }
        return idx
    }

    private func sharesTopOrigin(previous: [String], current: [String]) -> Bool {
        let anchorLen = min(3, min(previous.count, current.count))
        guard anchorLen > 0 else { return true }
        for idx in 0..<anchorLen where previous[idx] != current[idx] {
            return false
        }
        return true
    }

    private func detectScrollUpShift(previous: [String], current: [String]) -> Int? {
        // Ignore the bottom few lines of `previous` where TUI spinners/prompts mutate in place.
        let stablePrevCount = previous.count > 6 ? previous.count - 3 : previous.count
        let maxAnchor = min(3, min(stablePrevCount, current.count))
        guard maxAnchor >= 2 else { return nil }
        for anchorLen in stride(from: maxAnchor, through: 2, by: -1) {
            guard stablePrevCount > anchorLen else { continue }
            for shift in 1...(stablePrevCount - anchorLen) {
                var matched = true
                for offset in 0..<anchorLen where previous[shift + offset] != current[offset] {
                    matched = false
                    break
                }
                if matched {
                    return shift
                }
            }
        }
        return nil
    }
}
