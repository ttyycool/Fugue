import Foundation

/// Codex's asynchronous questions to the user (codex 0.179; TRAE, a Codex fork, the same), as
/// fugue-server reads them (`fugue_agents::codex_ask`).
///
/// The model calls `request_user_input_async {"questions": [{"title", "options"?}]}`; the call
/// returns `{"accepted":true}` at once and the turn goes on. The rollout shows the question as an
/// `item_completed` `AgentMessage` whose id is the call id, `delivery: "async"`, with the
/// questions; the user's answer comes back later as an ordinary user message:
///
///     <send_user_message_question_reply>
///     [{"answer":"…","question":"<title>","questionItemId":"[\"request_user_input_async\",\"<call id>\",<index>]"}]
///     </send_user_message_question_reply>
///
/// `send_message_to_user_async {"message"}` is a message for the user, accepted at once.
///
/// Deck shows a question as Claude Code's AskUserQuestion row and, while nobody answered it, as
/// the question card (`picker_kind` `codex_async` / `traex_async`), whose answer goes back as the
/// reply message pasted into that terminal and submitted with one Enter.
public enum DeckCodexAsyncQuestion {
    public static let askTool = "request_user_input_async"
    public static let messageTool = "send_message_to_user_async"
    public static let replyOpen = "<send_user_message_question_reply>"
    public static let replyClose = "</send_user_message_question_reply>"
    /// The row a question shows as: Claude Code's AskUserQuestion's.
    public static let toolName = "AskUserQuestion"

    public struct Question: Equatable, Sendable {
        public var title: String
        public var options: [String]
    }

    public struct Answer: Equatable, Sendable {
        public var callID: String
        public var index: Int
        public var question: String
        public var answer: String
    }

    /// The `picker_kind` of `agent`'s (`codex`, `traex`) async question.
    public static func pickerKind(agent: String) -> String { (agent == "traex" ? "traex" : "codex") + "_async" }

    public static func isAsyncPicker(_ kind: String?) -> Bool { kind?.hasSuffix("_async") == true }

    /// The questions in `{"questions": [...]}`.
    public static func questions(in object: [String: Any]) -> [Question] {
        ((object["questions"] as? [[String: Any]]) ?? []).compactMap { q in
            let title = ((q["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let options = ((q["options"] as? [String]) ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return Question(title: title, options: options)
        }
    }

    /// The questions of a call's `arguments` string.
    public static func questions(arguments: String) -> [Question] {
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return questions(in: object)
    }

    /// The questions of an async agent message, empty for any other item.
    public static func questions(ofItem item: [String: Any]) -> [Question] {
        guard (item["delivery"] as? String) == "async" else { return [] }
        return questions(in: item)
    }

    /// The message of `send_message_to_user_async`'s arguments.
    public static func message(arguments: String) -> String? {
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = (object["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else { return nil }
        return message
    }

    /// The answers of a reply message; nil when `text` is not one.
    public static func parseReply(_ text: String) -> [Answer]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(replyOpen), trimmed.hasSuffix(replyClose) else { return nil }
        let inner = trimmed.dropFirst(replyOpen.count).dropLast(replyClose.count)
        guard let data = inner.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        return entries.compactMap { e in
            guard let idText = e["questionItemId"] as? String, let idData = idText.data(using: .utf8),
                  let id = try? JSONSerialization.jsonObject(with: idData) as? [Any], id.count >= 2,
                  let callID = id[1] as? String else { return nil }
            return Answer(callID: callID, index: (id.count > 2 ? id[2] as? Int : nil) ?? 0,
                          question: (e["question"] as? String) ?? "", answer: (e["answer"] as? String) ?? "")
        }
    }

    /// What a reply reads as in the conversation: its answer, or "question: answer" lines.
    public static func replySummary(_ answers: [Answer]) -> String {
        if answers.count == 1 { return answers[0].answer }
        return answers.map { "\($0.question): \($0.answer)" }.joined(separator: "\n")
    }

    /// The reply message that answers `callID`'s questions, as Codex's terminal UI writes it.
    public static func replyText(callID: String, answers: [(index: Int, question: String, answer: String)]) -> String {
        func json(_ value: Any) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
        let entries: [[String: Any]] = answers.map { a in
            ["answer": a.answer, "question": a.question, "questionItemId": json([askTool, callID, a.index])]
        }
        return "\(replyOpen)\n\(json(entries))\n\(replyClose)"
    }

    /// The question row: the first question, the questions with their options listed.
    public static func toolSummary(_ questions: [Question]) -> DeckToolSummary {
        var tool = DeckToolSummary(name: toolName, detail: questions.first?.title ?? "")
        tool.output = questions.map { q in ([q.title] + q.options.map { "  · \($0)" }).joined(separator: "\n") }
            .joined(separator: "\n\n")
        return tool
    }

    /// The card for an unanswered question.
    public static func pendingQuestion(callID: String, questions: [Question], agent: String) -> DeckClaudePendingQuestion {
        DeckClaudePendingQuestion(
            tool_use_id: callID,
            questions: questions.map { q in
                DeckClaudePendingQuestion.Question(question: q.title, options: q.options.map { DeckClaudePendingQuestion.Option(label: $0) })
            },
            picker_kind: pickerKind(agent: agent),
            total_questions: questions.count
        )
    }

    /// The question a rollout leaves unanswered: asked by the call (or the agent message showing
    /// it), answered by a reply to it or any later prompt of the user's.
    public static func pendingQuestion(inRolloutLines lines: [String], agent: String) -> DeckClaudePendingQuestion? {
        var outstanding: (callID: String, questions: [Question])?
        func userMessage(_ text: String) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if let answers = parseReply(text) {
                if let o = outstanding, answers.contains(where: { $0.callID == o.callID }) { outstanding = nil }
            } else {
                outstanding = nil
            }
        }
        func asked(_ callID: String, _ questions: [Question]) {
            guard !callID.isEmpty, !questions.isEmpty, outstanding?.callID != callID else { return }
            outstanding = (callID, questions)
        }
        for line in lines {
            guard line.contains(askTool) || line.contains("UserMessage") || line.contains("\"user_message\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let payload = (obj["payload"] as? [String: Any]) ?? obj
            switch (payload["type"] as? String) ?? "" {
            case "function_call" where (payload["name"] as? String) == askTool:
                asked((payload["call_id"] as? String) ?? "", questions(arguments: (payload["arguments"] as? String) ?? ""))
            case "item_completed":
                guard let item = payload["item"] as? [String: Any] else { continue }
                switch (item["type"] as? String) ?? "" {
                case "AgentMessage": asked((item["id"] as? String) ?? "", questions(ofItem: item))
                case "UserMessage": userMessage(joinedText(item["content"]))
                default: break
                }
            case "user_message":
                userMessage((payload["message"] as? String) ?? "")
            default:
                break
            }
        }
        guard let o = outstanding else { return nil }
        return pendingQuestion(callID: o.callID, questions: o.questions, agent: agent)
    }

    /// The same for the end of a rollout file (the question can be many records back: the turn
    /// goes on after it).
    public static func pendingQuestion(inRolloutFile url: URL, agent: String) -> DeckClaudePendingQuestion? {
        DeckRolloutQuestions.read(url, kind: agent, marker: askTool, span: 2 << 20) {
            pendingQuestion(inRolloutLines: $0, agent: agent)
        }
    }

    static func joinedText(_ value: Any?) -> String {
        if let s = value as? String { return s }
        return ((value as? [Any]) ?? []).compactMap { part -> String? in
            if let s = part as? String { return s }
            return (part as? [String: Any])?["text"] as? String
        }.joined(separator: "\n")
    }
}
