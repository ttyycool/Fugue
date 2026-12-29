import Foundation
import FugueControlProtocol

/// Terminal resolution state shown on a settled Feishu Ask Card.
enum FeishuAskCardResolution: Equatable, Sendable {
    case answeredInFeishu(AgentAskAnswer)
    case answeredInTerminal(summary: String? = nil)
    case cancelled(reason: String?)
}

/// Builds interactive Feishu Card JSON 2.0 documents for agent questions
/// (Claude Code `AskUserQuestion`, Antigravity `ask_question`, Codex `request_user_input`).
enum FeishuAskCardBuilder {
    static let maxPromptChars = 600
    static let maxDescriptionChars = 180
    static let maxButtonLabelChars = 40
    static let maxQuickOptions = 4

    static func parseRecommendedLabel(_ raw: String) -> (displayLabel: String, isRecommended: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["(Recommended)", "（推荐）", "(推荐)", "[Recommended]", "[推荐]"]
        for prefix in prefixes {
            if trimmed.lowercased().hasPrefix(prefix.lowercased()) {
                let rest = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return (rest.isEmpty ? trimmed : rest, true)
            }
        }
        let suffixes = ["(Recommended)", "（推荐）", "(推荐)", "[Recommended]", "[推荐]"]
        for suffix in suffixes {
            if trimmed.lowercased().hasSuffix(suffix.lowercased()) {
                let rest = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return (rest.isEmpty ? trimmed : rest, true)
            }
        }
        return (trimmed, false)
    }

    static func buildPendingCardObject(
        askID: String,
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        mentionOpenID: String?
    ) -> [String: Any] {
        buildPendingCard(
            askID: askID,
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            mentionOpenID: mentionOpenID
        ).toJSONObject()
    }

    static func buildPendingCardData(
        askID: String,
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        mentionOpenID: String?
    ) throws -> Data {
        try buildPendingCard(
            askID: askID,
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            mentionOpenID: mentionOpenID
        ).encodedData()
    }

    static func buildResolvedCardObject(
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        resolution: FeishuAskCardResolution
    ) -> [String: Any] {
        buildResolvedCard(
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            resolution: resolution
        ).toJSONObject()
    }

    static func buildResolvedCardData(
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        resolution: FeishuAskCardResolution
    ) throws -> Data {
        try buildResolvedCard(
            agentName: agentName,
            workspaceName: workspaceName,
            tabTitle: tabTitle,
            questions: questions,
            resolution: resolution
        ).encodedData()
    }

    // MARK: - Pending Card

    private static func buildPendingCard(
        askID: String,
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        mentionOpenID: String?
    ) -> FeishuCard20 {
        let escapedAgent = FeishuStreamingCardBuilder.escapeMarkdownInline(agentName)
        let titleLine = "❓ **\(L(format: "%@ is asking", escapedAgent))**  <text_tag color='orange'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("Waiting for Answer")))</text_tag>"
        let mentionPrefix: String = {
            guard let cleanID = FeishuStreamingCardBuilder.sanitizedMentionOpenID(mentionOpenID) else { return "" }
            return "<at id=\(cleanID)></at> "
        }()
        let contextText = contextSubtitle(workspaceName: workspaceName, tabTitle: tabTitle)
        var elements: [FeishuCard20.Element] = [
            .markdown(.init(content: titleLine, margin: "0px 0px 2px 0px")),
        ]
        if !mentionPrefix.isEmpty || !contextText.isEmpty {
            let subline = "\(mentionPrefix)<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(contextText))</font>"
            elements.append(.markdown(.init(content: subline, text_size: "notation", margin: "0px 0px 6px 0px")))
        }
        elements.append(.hr(.init(margin: "2px 0px 6px 0px")))

        let isQuickSingleChoice = questions.count == 1
            && !questions[0].multiSelect
            && !questions[0].isTextOnly
            && !questions[0].options.isEmpty
            && questions[0].options.count <= maxQuickOptions

        let safeFormName = "ask_\(askID.filter { $0.isLetter || $0.isNumber }.prefix(24))"

        if isQuickSingleChoice, let q = questions.first {
            elements.append(contentsOf: questionMarkdownElements(q, index: 0, total: 1, includeDescriptions: true))
            for (optIndex, option) in q.options.enumerated() {
                let parsed = parseRecommendedLabel(option.label)
                let baseLabel = clipped(parsed.displayLabel, max: maxButtonLabelChars)
                let buttonLabel = parsed.isRecommended ? "\(baseLabel) (\(L("Recommended")))" : baseLabel
                elements.append(.button(.init(
                    text: .init(content: buttonLabel),
                    type: parsed.isRecommended ? "primary_filled" : "default",
                    width: "fill",
                    size: "medium",
                    margin: "2px 0px 2px 0px",
                    behaviors: [.callback([
                        "op": "ask_quick",
                        "ask_id": askID,
                        "opt_index": String(optIndex),
                    ])]
                )))
            }
            if q.allowCustomInput {
                elements.append(.form(.init(
                    name: safeFormName,
                    margin: "6px 0px 0px 0px",
                    elements: [
                        .input(.init(
                            name: "custom_0",
                            input_type: "text",
                            max_length: 1000,
                            margin: "0px",
                            placeholder: .init(content: L("Or type your own answer…"))
                        )),
                        .button(.init(
                            text: .init(content: L("Send Custom Answer")),
                            type: "default",
                            width: "fill",
                            size: "medium",
                            margin: "2px 0px 0px 0px",
                            behaviors: [.callback([
                                "op": "ask_submit",
                                "ask_id": askID,
                            ])],
                            name: "ask_submit_custom",
                            form_action_type: "submit"
                        )),
                    ]
                )))
            }
        } else {
            var formElements: [FeishuCard20.Element] = []
            for (qi, q) in questions.enumerated() {
                if qi > 0 {
                    formElements.append(.hr(.init(margin: "4px 0px 4px 0px")))
                }
                formElements.append(contentsOf: questionMarkdownElements(
                    q,
                    index: qi,
                    total: questions.count,
                    includeDescriptions: !q.multiSelect
                ))

                if q.isTextOnly || q.options.isEmpty {
                    formElements.append(.input(.init(
                        name: "custom_\(qi)",
                        input_type: "multiline_text",
                        max_length: 2000,
                        margin: "2px 0px 2px 0px",
                        placeholder: .init(content: L("Type your answer…")),
                        rows: 2,
                        auto_resize: true,
                        max_rows: 5
                    )))
                } else if q.multiSelect {
                    for (oi, opt) in q.options.enumerated() {
                        let parsed = parseRecommendedLabel(opt.label)
                        var text = parsed.isRecommended
                            ? "\(parsed.displayLabel) (\(L("Recommended")))"
                            : parsed.displayLabel
                        if let desc = opt.description, !desc.isEmpty {
                            text += " — \(clipped(desc, max: 80))"
                        }
                        formElements.append(.checker(.init(
                            name: "opt_\(qi)_\(oi)",
                            text: .init(content: clipped(text, max: 140)),
                            checked: false,
                            margin: "2px 0px 2px 0px"
                        )))
                    }
                    if q.allowCustomInput {
                        formElements.append(.input(.init(
                            name: "custom_\(qi)",
                            input_type: "text",
                            max_length: 1000,
                            margin: "4px 0px 2px 0px",
                            placeholder: .init(content: L("Or type your own answer…"))
                        )))
                    }
                } else {
                    var recommendedIndex: String?
                    let selectOptions: [FeishuCard20.SelectOption] = q.options.enumerated().map { oi, opt in
                        let parsed = parseRecommendedLabel(opt.label)
                        let idxStr = String(oi)
                        if parsed.isRecommended, recommendedIndex == nil {
                            recommendedIndex = idxStr
                        }
                        let shown = parsed.isRecommended
                            ? "\(parsed.displayLabel) (\(L("Recommended")))"
                            : parsed.displayLabel
                        return FeishuCard20.SelectOption(
                            text: .init(content: clipped(shown, max: 80)),
                            value: idxStr
                        )
                    }
                    formElements.append(.selectStatic(.init(
                        name: "pick_\(qi)",
                        behaviors: [],
                        margin: "2px 0px 2px 0px",
                        placeholder: .init(content: L("Choose an option")),
                        options: selectOptions,
                        initial_option: recommendedIndex
                    )))
                    if q.allowCustomInput {
                        formElements.append(.input(.init(
                            name: "custom_\(qi)",
                            input_type: "text",
                            max_length: 1000,
                            margin: "4px 0px 2px 0px",
                            placeholder: .init(content: L("Or type your own answer…"))
                        )))
                    }
                }
            }

            formElements.append(.button(.init(
                text: .init(content: L("Submit Answer")),
                type: "primary_filled",
                width: "fill",
                size: "medium",
                margin: "6px 0px 0px 0px",
                behaviors: [.callback([
                    "op": "ask_submit",
                    "ask_id": askID,
                ])],
                name: "ask_submit_btn",
                form_action_type: "submit"
            )))

            elements.append(.form(.init(
                name: safeFormName,
                margin: "2px 0px 0px 0px",
                elements: formElements
            )))
        }

        elements.append(.markdown(.init(
            content: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("You can answer here, reply directly to this card, or answer in the Fugue terminal (synced automatically).")))</font>",
            text_size: "notation",
            margin: "6px 0px 0px 0px"
        )))

        let summaryPrompt = clipped(questions.first?.prompt ?? L("Agent question"), max: 60)
        return FeishuCard20(
            config: .init(summary: .init(content: "❓ \(agentName): \(summaryPrompt)")),
            body: .init(padding: "12px 14px 12px 14px", elements: elements)
        )
    }

    // MARK: - Resolved Card

    private static func buildResolvedCard(
        agentName: String,
        workspaceName: String,
        tabTitle: String,
        questions: [AgentAskQuestion],
        resolution: FeishuAskCardResolution
    ) -> FeishuCard20 {
        let tagText: String
        let tagColor: String
        let statusLine: String
        switch resolution {
        case .answeredInFeishu:
            tagText = L("Answered")
            tagColor = "green"
            statusLine = L("Answer sent to the agent.")
        case .answeredInTerminal(let summary):
            tagText = L("Answered in Terminal")
            tagColor = "blue"
            if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                statusLine = "\(L("This question was answered directly in the Fugue terminal.")) → \(clipped(summary, max: 240))"
            } else {
                statusLine = L("This question was answered directly in the Fugue terminal.")
            }
        case .cancelled(let reason):
            tagText = L("Cancelled")
            tagColor = "neutral"
            if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                statusLine = reason
            } else {
                statusLine = L("This question was cancelled before an answer was submitted.")
            }
        }

        let escapedAgent = FeishuStreamingCardBuilder.escapeMarkdownInline(agentName)
        let titleLine = "❓ **\(escapedAgent)**  <text_tag color='\(tagColor)'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(tagText))</text_tag>"
        let contextText = contextSubtitle(workspaceName: workspaceName, tabTitle: tabTitle)

        var elements: [FeishuCard20.Element] = [
            .markdown(.init(content: titleLine, margin: "0px 0px 2px 0px")),
        ]
        if !contextText.isEmpty {
            elements.append(.markdown(.init(
                content: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(contextText))</font>",
                text_size: "notation",
                margin: "0px 0px 4px 0px"
            )))
        }
        elements.append(.hr(.init(margin: "2px 0px 6px 0px")))

        var summaryLines: [String] = []
        for (qi, q) in questions.enumerated() {
            let prefix = questions.count > 1 ? "\(qi + 1). " : ""
            let escapedPrompt = FeishuStreamingCardBuilder.escapeMarkdownInline(clipped(q.prompt, max: 200))
            if case .answeredInFeishu(let answer) = resolution {
                let resolved = answer.resolvedAnswerText(for: q, at: qi, emptyFallback: L("Skipped"))
                let escapedAnswer = FeishuStreamingCardBuilder.escapeMarkdownInline(clipped(resolved, max: 300))
                summaryLines.append("**\(prefix)\(escapedPrompt)**\n→ \(escapedAnswer)")
            } else {
                summaryLines.append("<font color='grey'>\(prefix)\(escapedPrompt)</font>")
            }
        }
        if !summaryLines.isEmpty {
            elements.append(.markdown(.init(
                content: summaryLines.joined(separator: "\n\n"),
                margin: "0px 0px 6px 0px"
            )))
        }
        elements.append(.markdown(.init(
            content: "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(statusLine))</font>",
            text_size: "notation",
            margin: "0px"
        )))

        return FeishuCard20(
            config: .init(summary: .init(content: "❓ \(agentName) · \(tagText)")),
            body: .init(padding: "12px 14px 12px 14px", elements: elements)
        )
    }

    // MARK: - Helpers

    private static func questionMarkdownElements(
        _ q: AgentAskQuestion,
        index: Int,
        total: Int,
        includeDescriptions: Bool
    ) -> [FeishuCard20.Element] {
        let kindLabel: String
        let kindColor: String
        if q.isTextOnly || q.options.isEmpty {
            kindLabel = L("Text answer")
            kindColor = "blue"
        } else if q.multiSelect {
            kindLabel = L("Multi-select")
            kindColor = "orange"
        } else {
            kindLabel = L("Single choice")
            kindColor = "blue"
        }
        let headerPart: String = {
            guard let header = q.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
                return kindLabel
            }
            return "\(header) · \(kindLabel)"
        }()

        var lines: [String] = [
            "<font color='\(kindColor)'>**\(FeishuStreamingCardBuilder.escapeMarkdownInline(headerPart))**</font>",
        ]
        let numberPrefix = total > 1 ? "\(index + 1). " : ""
        let escapedPrompt = FeishuStreamingCardBuilder.escapeMarkdownInline(clipped(q.prompt, max: maxPromptChars))
        lines.append("**\(numberPrefix)\(escapedPrompt)**")

        if includeDescriptions {
            let described = q.options.compactMap { opt -> String? in
                guard let desc = opt.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty else {
                    return nil
                }
                let parsed = parseRecommendedLabel(opt.label)
                let labelEsc = FeishuStreamingCardBuilder.escapeMarkdownInline(parsed.displayLabel)
                let tag = parsed.isRecommended ? " <text_tag color='green'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("Recommended")))</text_tag>" : ""
                let descEsc = FeishuStreamingCardBuilder.escapeMarkdownInline(clipped(desc, max: maxDescriptionChars))
                return "• **\(labelEsc)**\(tag)：<font color='grey'>\(descEsc)</font>"
            }
            if !described.isEmpty {
                lines.append(described.joined(separator: "\n"))
            }
        }

        return [.markdown(.init(content: lines.joined(separator: "\n"), margin: "2px 0px 4px 0px"))]
    }

    private static func contextSubtitle(workspaceName: String, tabTitle: String) -> String {
        let ws = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let tab = tabTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ws.isEmpty && !tab.isEmpty && ws != tab {
            return "\(ws) · \(tab)"
        }
        return !tab.isEmpty ? tab : ws
    }

    private static func clipped(_ text: String, max limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(Swift.max(1, limit - 1))) + "…"
    }
}
