import CoreFoundation
import Foundation

/// One selectable option inside an agent interactive question prompt.
public struct AgentAskOption: Equatable, Codable, Sendable {
    public var key: String
    public var label: String
    public var description: String?

    public init(key: String, label: String, description: String? = nil) {
        self.key = key
        self.label = label
        self.description = description
    }
}

/// Normalized interactive question presented by Claude Code (`AskUserQuestion`),
/// Antigravity (`ask_question`), or Codex (`request_user_input`).
public struct AgentAskQuestion: Equatable, Codable, Sendable {
    public var id: String
    public var header: String?
    public var prompt: String
    public var multiSelect: Bool
    public var isTextOnly: Bool
    public var allowCustomInput: Bool
    public var options: [AgentAskOption]

    public init(
        id: String,
        header: String? = nil,
        prompt: String,
        multiSelect: Bool = false,
        isTextOnly: Bool = false,
        allowCustomInput: Bool = true,
        options: [AgentAskOption] = []
    ) {
        self.id = id
        self.header = header
        self.prompt = prompt
        self.multiSelect = multiSelect
        self.isTextOnly = isTextOnly
        self.allowCustomInput = allowCustomInput
        self.options = options
    }
}

/// Resolution outcome sent from Fugue back to a waiting `ask-hook` CLI process.
public enum AgentAskResolutionKind: String, Codable, Equatable, Sendable {
    /// User answered the question(s) in Feishu.
    case answered
    /// Pass through to the agent's native terminal picker (unbound pane, user chose terminal, or timeout).
    case passthrough
    /// Cancelled before answering (pane closed, user interrupted, or card invalidated).
    case cancelled
    /// Timed out waiting for an answer.
    case timedOut = "timed_out"
}

/// Wire payload carrying the user's answer (or passthrough/cancel directive) back to the agent hook.
public struct AgentAskAnswer: Equatable, Codable, Sendable {
    public var kind: AgentAskResolutionKind
    /// Selected option keys per question index (`answersByQuestion.count == questions.count` when answered).
    public var answersByQuestion: [[String]]
    /// Per-question custom free-text override (replaces option picks for that question when non-empty).
    public var customAnswers: [String?]
    /// Whole-card freeform text reply (fallback for any question without an explicit pick/custom text).
    public var freeformReply: String?
    /// Human-readable reason (used for cancellation/timeout diagnostics).
    public var reason: String?

    public init(
        kind: AgentAskResolutionKind,
        answersByQuestion: [[String]] = [],
        customAnswers: [String?] = [],
        freeformReply: String? = nil,
        reason: String? = nil
    ) {
        self.kind = kind
        self.answersByQuestion = answersByQuestion
        self.customAnswers = customAnswers
        self.freeformReply = freeformReply
        self.reason = reason
    }

    public static func passthrough(reason: String? = nil) -> AgentAskAnswer {
        AgentAskAnswer(kind: .passthrough, reason: reason)
    }

    public static func cancelled(reason: String? = nil) -> AgentAskAnswer {
        AgentAskAnswer(kind: .cancelled, reason: reason)
    }

    public static func timedOut(reason: String? = nil) -> AgentAskAnswer {
        AgentAskAnswer(kind: .timedOut, reason: reason)
    }

    /// Resolves human-readable answer text for question at `index` (used for both Claude/Agy wire format and Feishu summary card).
    public func resolvedAnswerText(for question: AgentAskQuestion, at index: Int, emptyFallback: String = "") -> String {
        if customAnswers.indices.contains(index),
           let custom = customAnswers[index]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        if answersByQuestion.indices.contains(index), !answersByQuestion[index].isEmpty {
            let labels = answersByQuestion[index].map { key in
                question.options.first(where: { $0.key == key })?.label ?? key
            }
            return labels.joined(separator: ", ")
        }
        if let freeform = freeformReply?.trimmingCharacters(in: .whitespacesAndNewlines), !freeform.isEmpty {
            return freeform
        }
        return emptyFallback
    }
}

/// Parsed PreToolUse hook payload ready to send over Fugue's local control socket.
public struct ParsedAgentAskHookPayload: Equatable, Sendable {
    public var agent: String
    public var hookEventName: String
    public var callID: String?
    public var questions: [AgentAskQuestion]

    public init(
        agent: String,
        hookEventName: String,
        callID: String? = nil,
        questions: [AgentAskQuestion]
    ) {
        self.agent = agent
        self.hookEventName = hookEventName
        self.callID = callID
        self.questions = questions
    }
}

/// Parsed PostToolUse / PostToolUseFailure hook payload notifying Fugue that the terminal
/// question tool finished (answered in terminal or cancelled).
public struct ParsedAgentAskPostToolUsePayload: Equatable, Sendable {
    public var agent: String
    public var hookEventName: String
    public var callID: String?
    public var failed: Bool
    public var answerSummary: String?

    public init(
        agent: String,
        hookEventName: String,
        callID: String? = nil,
        failed: Bool = false,
        answerSummary: String? = nil
    ) {
        self.agent = agent
        self.hookEventName = hookEventName
        self.callID = callID
        self.failed = failed
        self.answerSummary = answerSummary
    }
}

/// Pure-Foundation adapters translating Claude Code (`AskUserQuestion`), Antigravity (`ask_question`),
/// and Codex (`request_user_input`) payloads to/from `AgentAskQuestion` & `AgentAskAnswer`.
public enum AgentAskAdapter: Sendable {
    // MARK: - Claude Code (PreToolUse / PostToolUse / PostToolUseFailure for AskUserQuestion)

    public static func parseClaudePreToolUse(data: Data) -> ParsedAgentAskHookPayload? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let eventName = (root["hook_event_name"] as? String) ?? ""
        guard eventName == "PreToolUse" || eventName == "PermissionRequest" else { return nil }
        guard (root["tool_name"] as? String) == "AskUserQuestion" else { return nil }
        guard let toolInput = root["tool_input"] as? [String: Any],
              let rawQuestions = toolInput["questions"] as? [[String: Any]],
              !rawQuestions.isEmpty else {
            return nil
        }

        var parsed: [AgentAskQuestion] = []
        for (idx, q) in rawQuestions.enumerated() {
            let prompt = ((q["question"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else { continue }
            let header = (q["header"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let multiSelect = boolValue(q["multiSelect"]) == true
            let rawOpts = (q["options"] as? [[String: Any]]) ?? []
            var seenKeys: Set<String> = []
            var options: [AgentAskOption] = []
            for (optIdx, opt) in rawOpts.enumerated() {
                let label = ((opt["label"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty else { continue }
                let rawKey = (opt["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var key = (rawKey?.isEmpty == false ? rawKey! : label)
                if seenKeys.contains(key) {
                    key = "\(key)#\(optIdx + 1)"
                }
                seenKeys.insert(key)
                let desc = (opt["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                options.append(AgentAskOption(
                    key: key,
                    label: label,
                    description: (desc?.isEmpty == false) ? desc : nil
                ))
            }
            parsed.append(AgentAskQuestion(
                id: "q\(idx)",
                header: (header?.isEmpty == false) ? header : nil,
                prompt: prompt,
                multiSelect: multiSelect,
                isTextOnly: options.isEmpty,
                allowCustomInput: true,
                options: options
            ))
        }
        guard !parsed.isEmpty else { return nil }

        let callID = (root["tool_use_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedAgentAskHookPayload(
            agent: "claude",
            hookEventName: eventName,
            callID: (callID?.isEmpty == false) ? callID : nil,
            questions: parsed
        )
    }

    public static func parseClaudePostToolUse(data: Data) -> ParsedAgentAskPostToolUsePayload? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let eventName = (root["hook_event_name"] as? String) ?? ""
        guard eventName == "PostToolUse" || eventName == "PostToolUseFailure" else { return nil }
        guard (root["tool_name"] as? String) == "AskUserQuestion" else { return nil }
        let callID = (root["tool_use_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let errorText = (root["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = (eventName == "PostToolUseFailure") || (errorText?.isEmpty == false)

        let summary: String? = {
            guard !failed else { return nil }
            if let resp = root["tool_response"] as? [String: Any],
               let answers = resp["answers"] as? [String: String], !answers.isEmpty {
                let ordered = answers.keys.sorted().compactMap { key -> String? in
                    let val = answers[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return val.isEmpty ? nil : val
                }
                return ordered.isEmpty ? nil : ordered.joined(separator: " / ")
            }
            if let respStr = (root["tool_response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !respStr.isEmpty {
                return respStr
            }
            return nil
        }()

        return ParsedAgentAskPostToolUsePayload(
            agent: "claude",
            hookEventName: eventName,
            callID: (callID?.isEmpty == false) ? callID : nil,
            failed: failed,
            answerSummary: summary
        )
    }

    // MARK: - Antigravity (`agy` PreToolUse / PostToolUse for `ask_question`)

    public static func parseAgyPreToolUse(data: Data) -> ParsedAgentAskHookPayload? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let eventName = root["hookEventName"] as? String, !eventName.isEmpty, eventName != "PreToolUse" {
            return nil
        }
        guard let toolCall = root["toolCall"] as? [String: Any],
              (toolCall["name"] as? String) == "ask_question",
              let args = toolCall["args"] as? [String: Any],
              let rawQuestions = args["questions"] as? [[String: Any]],
              !rawQuestions.isEmpty else {
            return nil
        }

        var parsed: [AgentAskQuestion] = []
        for (idx, q) in rawQuestions.enumerated() {
            guard let prompt = (q["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty,
                  let rawOptions = q["options"] as? [String],
                  rawOptions.count >= 2 else {
                return nil
            }
            let multiSelect = boolValue(q["is_multi_select"]) == true
            // Positional keys ("1", "2", ...) protect against duplicate option labels in agy.
            let options = rawOptions.enumerated().map { optIdx, label in
                AgentAskOption(key: String(optIdx + 1), label: label)
            }
            parsed.append(AgentAskQuestion(
                id: "q\(idx)",
                header: nil,
                prompt: prompt,
                multiSelect: multiSelect,
                isTextOnly: false,
                allowCustomInput: true,
                options: options
            ))
        }
        guard !parsed.isEmpty else { return nil }
        let callID = (toolCall["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedAgentAskHookPayload(
            agent: "agy",
            hookEventName: "PreToolUse",
            callID: (callID?.isEmpty == false) ? callID : nil,
            questions: parsed
        )
    }

    public static func parseAgyPostToolUse(data: Data) -> ParsedAgentAskPostToolUsePayload? {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let eventName = root["hookEventName"] as? String, !eventName.isEmpty, eventName != "PostToolUse" {
            return nil
        }
        guard let toolCall = root["toolCall"] as? [String: Any],
              (toolCall["name"] as? String) == "ask_question" else {
            return nil
        }
        let callID = (toolCall["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let errorText = (root["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = (errorText?.isEmpty == false)
        return ParsedAgentAskPostToolUsePayload(
            agent: "agy",
            hookEventName: "PostToolUse",
            callID: (callID?.isEmpty == false) ? callID : nil,
            failed: failed,
            answerSummary: nil
        )
    }

    // MARK: - Codex (`request_user_input` rollout arguments)

    /// Parses Codex's `request_user_input` tool-call JSON arguments.
    /// Returns `nil` for malformed payloads or any batch containing `isSecret: true` (never sent to chat).
    public static func parseCodexRequestUserInput(argumentsJSON: String) -> [AgentAskQuestion]? {
        guard let data = argumentsJSON.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawQuestions = root["questions"] as? [[String: Any]],
              !rawQuestions.isEmpty else {
            return nil
        }
        var seenIDs: Set<String> = []
        var parsed: [AgentAskQuestion] = []
        for (idx, q) in rawQuestions.enumerated() {
            if boolValue(q["isSecret"]) == true {
                return nil
            }
            let rawID = (q["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawID?.isEmpty == false) ? rawID! : "q\(idx)"
            guard !seenIDs.contains(id) else { return nil }
            seenIDs.insert(id)

            let rawPrompt = (q["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawHeader = (q["header"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt: String
            if let rawPrompt, !rawPrompt.isEmpty {
                prompt = rawPrompt
            } else if let rawHeader, !rawHeader.isEmpty {
                prompt = rawHeader
            } else {
                prompt = "Question \(idx + 1)"
            }
            let multiSelect = boolValue(q["multiSelect"]) == true
            let rawOptsValue = q["options"]
            if rawOptsValue == nil || rawOptsValue is NSNull {
                guard !multiSelect else { return nil }
                parsed.append(AgentAskQuestion(
                    id: id,
                    header: (rawHeader?.isEmpty == false && rawHeader != prompt) ? rawHeader : nil,
                    prompt: prompt,
                    multiSelect: false,
                    isTextOnly: true,
                    allowCustomInput: true,
                    options: []
                ))
            } else if let rawOpts = rawOptsValue as? [[String: Any]], rawOpts.count >= 2 {
                var seenLabels: Set<String> = []
                var options: [AgentAskOption] = []
                for opt in rawOpts {
                    guard let label = (opt["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !label.isEmpty,
                          !seenLabels.contains(label) else {
                        return nil
                    }
                    seenLabels.insert(label)
                    let desc = (opt["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    options.append(AgentAskOption(
                        key: label,
                        label: label,
                        description: (desc?.isEmpty == false) ? desc : nil
                    ))
                }
                parsed.append(AgentAskQuestion(
                    id: id,
                    header: (rawHeader?.isEmpty == false && rawHeader != prompt) ? rawHeader : nil,
                    prompt: prompt,
                    multiSelect: multiSelect,
                    isTextOnly: false,
                    allowCustomInput: true,
                    options: options
                ))
            } else {
                return nil
            }
        }
        return parsed.isEmpty ? nil : parsed
    }

    // MARK: - Wire JSON Helpers

    public static func encodeQuestionsJSON(_ questions: [AgentAskQuestion]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(questions) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decodeQuestionsJSON(_ json: String) -> [AgentAskQuestion]? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([AgentAskQuestion].self, from: data)
    }

    public static func encodeAnswerJSON(_ answer: AgentAskAnswer) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(answer) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decodeAnswerJSON(_ json: String) -> AgentAskAnswer? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AgentAskAnswer.self, from: data)
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        guard let num = value as? NSNumber,
              CFGetTypeID(num) == CFBooleanGetTypeID() else {
            return nil
        }
        return num.boolValue
    }
}
