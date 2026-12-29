import Foundation
import FugueCodingAgents
import FugueFoundation

// MARK: - Typed Codable Feishu Card JSON 2.0 DSL

/// Strongly-typed Feishu Card JSON 2.0 document replacing untyped `[String: Any]` dictionaries
/// and duplicated `build*CardObject` / `build*CardData` pairs.
struct FeishuCard20: Encodable, Sendable {
    var schema: String = "2.0"
    var config: Config
    var body: Body

    struct Config: Encodable, Sendable {
        var width_mode: String = "fill"
        var update_multi: Bool = true
        var summary: Summary
        var style: Style = Style()

        struct Summary: Encodable, Sendable {
            var content: String
        }

        struct Style: Encodable, Sendable {
            var color: ColorPalette = ColorPalette()
        }

        struct ColorPalette: Encodable, Sendable {
            var mm_ink: AdaptiveColor = AdaptiveColor(
                light_mode: "rgba(28,31,36,1)",
                dark_mode: "rgba(244,246,248,1)"
            )
        }

        struct AdaptiveColor: Encodable, Sendable {
            var light_mode: String
            var dark_mode: String
        }
    }

    struct Body: Encodable, Sendable {
        var direction: String = "vertical"
        var horizontal_spacing: String = "8px"
        var vertical_spacing: String = "6px"
        var padding: String
        var elements: [Element]
    }

    struct PlainText: Encodable, Sendable {
        var tag: String = "plain_text"
        var content: String
    }

    enum Behavior: Encodable, Sendable {
        case callback([String: String])
        case openURL(String)

        private enum CodingKeys: String, CodingKey {
            case type
            case value
            case default_url
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .callback(let value):
                try container.encode("callback", forKey: .type)
                try container.encode(value, forKey: .value)
            case .openURL(let url):
                try container.encode("open_url", forKey: .type)
                try container.encode(url, forKey: .default_url)
            }
        }
    }

    struct SelectOption: Encodable, Sendable {
        var text: PlainText
        var value: String
    }

    struct Column: Encodable, Sendable {
        var tag: String = "column"
        var width: String
        var weight: Int? = nil
        var elements: [Element]
    }

    struct StandardIcon: Encodable, Sendable {
        var tag: String = "standard_icon"
        var token: String
        var color: String
        var size: String
    }

    struct CollapsibleHeader: Encodable, Sendable {
        var title: MarkdownTitle
        var vertical_align: String = "center"
        var padding: String = "2px 4px 2px 4px"
        var icon: StandardIcon
        var icon_position: String = "right"
        var icon_expanded_angle: Int = -180

        struct MarkdownTitle: Encodable, Sendable {
            var tag: String = "markdown"
            var content: String
        }
    }

    struct Border: Encodable, Sendable {
        var color: String
        var corner_radius: String
    }

    struct MarkdownElement: Encodable, Sendable {
        var tag: String = "markdown"
        var element_id: String? = nil
        var content: String
        var text_align: String = "left"
        var text_size: String = "normal"
        var margin: String
    }

    struct HRElement: Encodable, Sendable {
        var tag: String = "hr"
        var margin: String
    }

    struct FormElement: Encodable, Sendable {
        var tag: String = "form"
        var name: String
        var direction: String = "vertical"
        var vertical_spacing: String = "8px"
        var margin: String
        var elements: [Element]
    }

    struct InputElement: Encodable, Sendable {
        var tag: String = "input"
        var name: String
        var input_type: String
        var width: String = "fill"
        var max_length: Int = 1000
        var margin: String
        var placeholder: PlainText
        var rows: Int? = nil
        var auto_resize: Bool? = nil
        var max_rows: Int? = nil
        var default_value: String? = nil
    }

    struct SelectStaticElement: Encodable, Sendable {
        var tag: String = "select_static"
        var name: String
        var behaviors: [Behavior]
        var width: String = "fill"
        var margin: String
        var placeholder: PlainText
        var options: [SelectOption]
        var initial_option: String? = nil
    }

    struct CheckerElement: Encodable, Sendable {
        var tag: String = "checker"
        var name: String
        var text: PlainText
        var checked: Bool
        var margin: String
    }

    struct ButtonElement: Encodable, Sendable {
        var tag: String = "button"
        var text: PlainText
        var type: String
        var width: String
        var size: String
        var margin: String
        var behaviors: [Behavior]
        var name: String? = nil
        var form_action_type: String? = nil
    }

    struct ColumnSetElement: Encodable, Sendable {
        var tag: String = "column_set"
        var flex_mode: String = "none"
        var horizontal_spacing: String? = nil
        var background_style: String? = nil
        var margin: String
        var columns: [Column]
    }

    struct CollapsiblePanelElement: Encodable, Sendable {
        var tag: String = "collapsible_panel"
        var expanded: Bool = false
        var vertical_spacing: String = "4px"
        var padding: String = "6px 10px 6px 10px"
        var margin: String
        var header: CollapsibleHeader
        var border: Border
        var elements: [Element]
    }

    indirect enum Element: Encodable, Sendable {
        case markdown(MarkdownElement)
        case hr(HRElement)
        case form(FormElement)
        case input(InputElement)
        case selectStatic(SelectStaticElement)
        case checker(CheckerElement)
        case button(ButtonElement)
        case columnSet(ColumnSetElement)
        case collapsiblePanel(CollapsiblePanelElement)

        func encode(to encoder: Encoder) throws {
            switch self {
            case .markdown(let e): try e.encode(to: encoder)
            case .hr(let e): try e.encode(to: encoder)
            case .form(let e): try e.encode(to: encoder)
            case .input(let e): try e.encode(to: encoder)
            case .selectStatic(let e): try e.encode(to: encoder)
            case .checker(let e): try e.encode(to: encoder)
            case .button(let e): try e.encode(to: encoder)
            case .columnSet(let e): try e.encode(to: encoder)
            case .collapsiblePanel(let e): try e.encode(to: encoder)
            }
        }

        func toJSONObject() -> [String: Any] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(self),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return dict
        }
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func toJSONObject() -> [String: Any] {
        guard let data = try? encodedData(),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }
}

// MARK: - Feishu Card JSON 2.0 Builder (Minimalist Display-Only Cards + Thread-Reply Workflow)

struct FeishuRelaySourceCardContext: Equatable, Sendable {
    var sourceAgentName: String
    var sourceWorkspaceName: String
    var sourceDisplayPath: String
}

enum FeishuStreamingCardBuilder {
    /// Hard encoded-JSON ceiling per Feishu Card 2.0 payload (Feishu rejects payloads > 30 KB).
    static let maxEncodedCardBytes = 29_500
    static let maxHeaderTitleLength = 80
    static let maxCustomHeaderTitleLength = FeishuScheduleTitleTemplate.maxRenderedLength
    static let mentionFooterElementID = "fugue_card_mention_footer"

    /// Normalizes a topic root card title to a single line capped at `maxLength` characters (default 120).
    static func truncatedTopicTitle(
        _ raw: String,
        maxLength: Int = FeishuScheduleTitleTemplate.maxRenderedLength
    ) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxLength >= 2, collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    private static let mentionOpenIDRegex: NSRegularExpression = compileStaticRegex(
        #"^ou_[A-Za-z0-9_-]+$"#
    )

    /// Validates and returns a normalized Feishu user `open_id` (`ou_...`), or `nil` when absent/invalid.
    static func sanitizedMentionOpenID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              FeishuTerminalOutputSegmenter.matchesRegex(trimmed, mentionOpenIDRegex) else {
            return nil
        }
        return trimmed
    }

    // MARK: - Topic Root Card

    static func makeTopicRootCard(
        agentName: String,
        tabTitle: String,
        workspaceName: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        blockID: String = "",
        allowInboundControl: Bool = true,
        webTerminalURL: String? = nil,
        enableWebTerminalCallback: Bool = false,
        enableShareToGroupCallback: Bool = false,
        requiresGroupBotMention: Bool = false,
        botMentionName: String? = nil,
        mentionScopeMissing: Bool = true,
        mentionOpenID: String? = nil,
        layout: FeishuSessionLayout = .topic,
        customTitle: String? = nil
    ) -> FeishuCard20 {
        let trimmedCustomTitle = customTitle.map { truncatedTopicTitle($0) } ?? ""
        let title: String
        let subtitleMeta: String
        if !trimmedCustomTitle.isEmpty {
            title = trimmedCustomTitle
            let cleanAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanWorkspace = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanAgent.isEmpty && !cleanWorkspace.isEmpty && cleanAgent.lowercased() != cleanWorkspace.lowercased() {
                subtitleMeta = escapeMarkdownInline("\(cleanAgent) · \(cleanWorkspace)")
            } else if !cleanAgent.isEmpty {
                subtitleMeta = escapeMarkdownInline(cleanAgent)
            } else {
                subtitleMeta = escapeMarkdownInline(cleanWorkspace)
            }
        } else {
            let cleanedTab = cleanCardSubtitle(tabTitle, agentName: agentName)
            let contextLabel = cleanedTab.isEmpty ? cleanCardSubtitle(workspaceName, agentName: agentName) : cleanedTab
            let lowerContext = contextLabel.lowercased()
            let lowerAgent = agentName.lowercased()
            if contextLabel.isEmpty || lowerContext == lowerAgent {
                title = agentName
            } else if lowerContext.hasPrefix(lowerAgent + " · ") || lowerContext.hasPrefix(lowerAgent + " ") {
                title = contextLabel
            } else {
                title = "\(agentName) · \(contextLabel)"
            }
            subtitleMeta = escapeMarkdownInline(workspaceName)
        }
        let hint: String
        if activityState == .exited {
            hint = L("This agent session has exited.")
        } else if layout == .flat {
            hint = flatTopicRootHint(
                allowInboundControl: allowInboundControl,
                requiresGroupBotMention: requiresGroupBotMention,
                botMentionName: botMentionName
            )
        } else if !allowInboundControl {
            hint = L("Open this thread to follow live terminal output from this agent window.")
        } else if requiresGroupBotMention {
            let trimmedBot = botMentionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch (trimmedBot.isEmpty, mentionScopeMissing) {
            case (false, true):
                hint = L(format: "In group threads, reply with @%@ to send prompts (enable im:message.group_msg in Feishu Console for @-free replies).", trimmedBot)
            case (true, true):
                hint = L("In group threads, @mention the bot when replying to send prompts (enable im:message.group_msg in Feishu Console for @-free replies).")
            case (false, false):
                hint = L(format: "In group threads, reply with @%@ to send prompts.", trimmedBot)
            case (true, false):
                hint = L("In group threads, @mention the bot when replying to send prompts.")
            }
        } else {
            hint = L("Open this thread and reply directly to send prompts to the agent window.")
        }
        var elements: [FeishuCard20.Element] = [
            makeMarkdownElement("<font color='grey'>📂 \(escapeMarkdownInline(displayPath))\n\(activityState == .exited ? "⏹" : "💬") \(escapeMarkdownInline(hint))</font>")
        ]

        var actionButtons: [FeishuCard20.ButtonElement] = []
        if activityState != .exited {
            if let webURL = webTerminalURL?.trimmingCharacters(in: .whitespacesAndNewlines), !webURL.isEmpty {
                actionButtons.append(makeOpenURLButtonElement(
                    title: "🖥 \(L("Live Web Terminal"))",
                    type: "default",
                    url: webURL,
                    width: "default",
                    size: "small",
                    margin: "0px"
                ))
            } else if enableWebTerminalCallback && !blockID.isEmpty {
                actionButtons.append(makeButtonElement(
                    title: "🖥 \(L("Live Web Terminal"))",
                    type: "default",
                    value: ["op": "open_web_terminal", "block": blockID],
                    width: "default",
                    size: "small",
                    margin: "0px"
                ))
            }

            if allowInboundControl && !blockID.isEmpty {
                actionButtons.append(makeButtonElement(
                    title: "⇄ \(L("Relay to Another Agent…"))",
                    type: "default",
                    value: ["op": "open_relay_launcher", "block": blockID],
                    width: "default",
                    size: "small",
                    margin: "0px"
                ))
            }

            if enableShareToGroupCallback && !blockID.isEmpty {
                actionButtons.append(makeButtonElement(
                    title: "📤 \(L("Share to Group…"))",
                    type: "default",
                    value: ["op": "open_share_picker", "block": blockID],
                    width: "default",
                    size: "small",
                    margin: "0px"
                ))
            }
        }

        if actionButtons.count == 1 {
            var single = actionButtons[0]
            single.margin = "4px 16px 0px 16px"
            elements.append(.button(single))
        } else if actionButtons.count > 1 {
            elements.append(makeHorizontalButtonRowElement(actionButtons, margin: "4px 16px 0px 16px"))
        }

        return makeCardShell(
            title: title,
            tagText: activityState.label,
            tagColor: activityState.textTagColor,
            subtitleMeta: subtitleMeta,
            summary: "\(activityState.badgeEmoji) \(title)",
            footer: nil,
            mentionOpenID: mentionOpenID,
            maxTitleLength: trimmedCustomTitle.isEmpty ? maxHeaderTitleLength : maxCustomHeaderTitleLength,
            elements: elements
        )
    }

    /// Root card hint for a tab bound to a flat group, whose output arrives as ordinary chat messages.
    private static func flatTopicRootHint(
        allowInboundControl: Bool,
        requiresGroupBotMention: Bool,
        botMentionName: String?
    ) -> String {
        guard allowInboundControl else {
            return L("Live terminal output from this terminal tab follows in this group.")
        }
        guard requiresGroupBotMention else {
            return L("This group is bound to this terminal tab: messages go straight to it. Send /unbind to release the tab or /bind to switch tabs.")
        }
        let trimmedBot = botMentionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedBot.isEmpty {
            return L(format: "This group is bound to this terminal tab: messages with @%@ go straight to it. Send /unbind to release the tab or /bind to switch tabs.", trimmedBot)
        }
        return L("This group is bound to this terminal tab: messages that @mention the bot go straight to it. Send /unbind to release the tab or /bind to switch tabs.")
    }

    static func buildTopicRootCardObject(
        agentName: String,
        tabTitle: String,
        workspaceName: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        blockID: String = "",
        allowInboundControl: Bool = true,
        webTerminalURL: String? = nil,
        enableWebTerminalCallback: Bool = false,
        enableShareToGroupCallback: Bool = false,
        requiresGroupBotMention: Bool = false,
        botMentionName: String? = nil,
        mentionScopeMissing: Bool = true,
        mentionOpenID: String? = nil,
        layout: FeishuSessionLayout = .topic,
        customTitle: String? = nil
    ) -> [String: Any] {
        makeTopicRootCard(
            agentName: agentName,
            tabTitle: tabTitle,
            workspaceName: workspaceName,
            displayPath: displayPath,
            activityState: activityState,
            blockID: blockID,
            allowInboundControl: allowInboundControl,
            webTerminalURL: webTerminalURL,
            enableWebTerminalCallback: enableWebTerminalCallback,
            enableShareToGroupCallback: enableShareToGroupCallback,
            requiresGroupBotMention: requiresGroupBotMention,
            botMentionName: botMentionName,
            mentionScopeMissing: mentionScopeMissing,
            mentionOpenID: mentionOpenID,
            layout: layout,
            customTitle: customTitle
        ).toJSONObject()
    }

    static func buildTopicRootCardData(
        agentName: String,
        tabTitle: String,
        workspaceName: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        blockID: String = "",
        allowInboundControl: Bool = true,
        webTerminalURL: String? = nil,
        enableWebTerminalCallback: Bool = false,
        enableShareToGroupCallback: Bool = false,
        requiresGroupBotMention: Bool = false,
        botMentionName: String? = nil,
        mentionScopeMissing: Bool = true,
        mentionOpenID: String? = nil,
        layout: FeishuSessionLayout = .topic,
        customTitle: String? = nil
    ) throws -> Data {
        try makeTopicRootCard(
            agentName: agentName,
            tabTitle: tabTitle,
            workspaceName: workspaceName,
            displayPath: displayPath,
            activityState: activityState,
            blockID: blockID,
            allowInboundControl: allowInboundControl,
            webTerminalURL: webTerminalURL,
            enableWebTerminalCallback: enableWebTerminalCallback,
            enableShareToGroupCallback: enableShareToGroupCallback,
            requiresGroupBotMention: requiresGroupBotMention,
            botMentionName: botMentionName,
            mentionScopeMissing: mentionScopeMissing,
            mentionOpenID: mentionOpenID,
            layout: layout,
            customTitle: customTitle
        ).encodedData()
    }

    // MARK: - Web Terminal Access Card

    static func makeWebTerminalAccessCard(
        agentName: String,
        workspaceName: String,
        displayPath: String,
        url: String,
        writable: Bool,
        mentionOpenID: String? = nil
    ) -> FeishuCard20 {
        let modeHint = writable
            ? L("Real-time xterm.js view + interactive keyboard/toolbar control.")
            : L("Real-time xterm.js read-only live view.")
        let elements: [FeishuCard20.Element] = [
            makeMarkdownElement("<font color='grey'>📂 \(escapeMarkdownInline(displayPath))\n\(escapeMarkdownInline(modeHint))</font>"),
            .button(makeOpenURLButtonElement(
                title: "🖥 \(L("Open Live Web Terminal"))",
                type: "primary",
                url: url,
                width: "default",
                size: "small",
                margin: "4px 16px 0px 16px"
            ))
        ]
        return makeCardShell(
            title: "🖥 \(agentName)",
            tagText: writable ? L("Interactive") : L("Read-only"),
            tagColor: writable ? "blue" : "neutral",
            subtitleMeta: escapeMarkdownInline(workspaceName),
            summary: "🖥 \(agentName) · \(L("Live Web Terminal"))",
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: elements
        )
    }

    static func buildWebTerminalAccessCardData(
        agentName: String,
        workspaceName: String,
        displayPath: String,
        url: String,
        writable: Bool,
        mentionOpenID: String? = nil
    ) throws -> Data {
        try makeWebTerminalAccessCard(
            agentName: agentName,
            workspaceName: workspaceName,
            displayPath: displayPath,
            url: url,
            writable: writable,
            mentionOpenID: mentionOpenID
        ).encodedData()
    }

    // MARK: - Proactive CLI / Agent Card

    static func buildProactiveCardData(
        title: String?,
        markdown: String,
        mentionOpenIDs: [String] = []
    ) throws -> Data {
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanMarkdown = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        let validMentions = mentionOpenIDs.compactMap(sanitizedMentionOpenID)

        var elements: [FeishuCard20.Element] = []
        if !cleanMarkdown.isEmpty {
            elements.append(makeMarkdownElement(cleanMarkdown))
        }
        if validMentions.count > 1 {
            let atLine = validMentions.map { "<at id=\($0)></at>" }.joined(separator: " ")
            elements.append(.markdown(FeishuCard20.MarkdownElement(
                element_id: mentionFooterElementID,
                content: atLine,
                text_align: "left",
                text_size: "notation",
                margin: "2px 16px 0px 16px"
            )))
        }
        if elements.isEmpty {
            elements.append(makeMarkdownElement(cleanTitle.isEmpty ? "…" : cleanTitle))
        }

        let singleMention = validMentions.count == 1 ? validMentions[0] : nil
        if !cleanTitle.isEmpty {
            let card = makeCardShell(
                title: cleanTitle,
                tagText: "",
                tagColor: "blue",
                subtitleMeta: "",
                summary: cleanTitle,
                footer: nil,
                mentionOpenID: singleMention,
                elements: elements
            )
            return try card.encodedData()
        }

        if let singleMention {
            elements.append(.markdown(FeishuCard20.MarkdownElement(
                element_id: mentionFooterElementID,
                content: "<at id=\(singleMention)></at>",
                text_align: "left",
                text_size: "notation",
                margin: "2px 16px 0px 16px"
            )))
        }
        let summaryText = cleanMarkdown.components(separatedBy: .newlines).first.map { String($0.prefix(80)) } ?? "Fugue"
        let card = FeishuCard20(
            config: FeishuCard20.Config(
                summary: FeishuCard20.Config.Summary(content: summaryText)
            ),
            body: FeishuCard20.Body(
                padding: "12px 0px 12px 0px",
                elements: elements
            )
        )
        return try card.encodedData()
    }

    // MARK: - Terminal Segment Card (Single-Pass Preclassified Support)

    static func makeTerminalSegmentCard(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        terminalText: String,
        segmentIndex: Int = 1,
        isSealed: Bool = false,
        pendingPrompt: String? = nil,
        blockID: String = "",
        allowInboundControl: Bool = true,
        mentionOpenID: String? = nil,
        preclassifiedVisibleItems: [FeishuClassifiedCoalescedItem]? = nil,
        displayOptions: FeishuOutputDisplayOptions = .default,
        footer: String? = nil,
        cursorQuestion: CursorPendingQuestion? = nil
    ) -> FeishuCard20 {
        let trimmedTerminal = terminalText.trimmingCharacters(in: .newlines)

        let tagColor: String
        let tagText: String
        if isSealed {
            tagColor = "neutral"
            tagText = segmentIndex > 1
                ? L(format: "Segment %d", segmentIndex)
                : L("Completed")
        } else {
            tagColor = activityState.textTagColor
            tagText = segmentIndex > 1
                ? "\(activityState.label) · \(L(format: "Segment %d", segmentIndex))"
                : activityState.label
        }

        let emptyPlaceholder = activityState == .exited
            ? L("(Agent session exited)")
            : L("(Waiting for agent terminal output…)")

        let hasTerminalContent: Bool
        let visibleItems: [FeishuClassifiedCoalescedItem]
        if let preclassified = preclassifiedVisibleItems {
            visibleItems = normalizeVisibleItemsForDisplay(redactVisibleItems(preclassified))
            hasTerminalContent = !visibleItems.isEmpty
        } else {
            let sanitizedTerminal = redactSensitiveAuditPatterns(trimmedTerminal)
            let rawItems = sanitizedTerminal.isEmpty
                ? []
                : FeishuOutputClassifier
                    .classifyNormalizedLines(sanitizedTerminal.components(separatedBy: "\n"))
                    .coalescedItems(hiding: displayOptions.hiddenCategories)
            visibleItems = normalizeVisibleItemsForDisplay(rawItems)
            hasTerminalContent = !visibleItems.isEmpty
        }

        let summary = buildCardPreviewSummary(
            agentName: agentName,
            visibleItems: visibleItems,
            fallbackPrompt: pendingPrompt,
            emptyPlaceholder: emptyPlaceholder
        )

        var elements: [FeishuCard20.Element]
        if hasTerminalContent {
            elements = makeDirectTerminalBodyCardElements(from: visibleItems, emptyPlaceholder: emptyPlaceholder)
        } else if let pendingPrompt, !pendingPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cleanPrompt = escapeMarkdownInline(redactSensitiveAuditPatterns(pendingPrompt.trimmingCharacters(in: .whitespacesAndNewlines)))
            elements = [
                makeMarkdownElement("**› \(cleanPrompt)**\n<font color='grey'>\(emptyPlaceholder)</font>")
            ]
        } else if cursorQuestion != nil {
            elements = []
        } else {
            elements = [
                makeMarkdownElement("<font color='grey'>\(emptyPlaceholder)</font>")
            ]
        }

        if let cursorQuestion, !isSealed, allowInboundControl, !blockID.isEmpty {
            elements.append(contentsOf: makeCursorQuestionElements(question: cursorQuestion, blockID: blockID))
        }

        let cleanedTab = cleanCardSubtitle(tabTitle, agentName: agentName)
        let resolvedSubtitle = cleanedTab.isEmpty ? displayPath : cleanedTab

        let card = makeCardShell(
            title: agentName,
            tagText: tagText,
            tagColor: tagColor,
            subtitleMeta: escapeMarkdownInline(resolvedSubtitle),
            summary: summary,
            footer: footer,
            mentionOpenID: mentionOpenID,
            elements: elements
        )
        return enforceEncodedByteBudget(on: card, maxBytes: maxEncodedCardBytes)
    }

    /// Guarantees the serialized Card 2.0 JSON never exceeds `maxBytes` (Feishu's 30 KB API cap).
    /// Fast path returns untouched when already within budget; otherwise compacts collapsible tool
    /// panel bodies first (preserving all panel titles and narrative prose) before trimming body
    /// markdown cleanly on line boundaries with balanced code fences.
    static func enforceEncodedByteBudget(
        on card: FeishuCard20,
        maxBytes: Int = maxEncodedCardBytes
    ) -> FeishuCard20 {
        guard maxBytes >= 2_048 else { return card }
        var working = card
        guard let initialSize = try? working.encodedData().count, initialSize > maxBytes else {
            return working
        }

        let panelEllipsis = "\n<font color='grey'>… (trimmed to fit Feishu 30 KB card limit)</font>"
        let bodyEllipsis = "\n\n<font color='grey'>… (trimmed to fit Feishu 30 KB card limit)</font>"
        let minKept = 64
        let minPanelTargetBytes = minKept + panelEllipsis.utf8.count + 32
        let minBodyTargetBytes = minKept + bodyEllipsis.utf8.count + 32

        // Pass 1: compact collapsible tool panel bodies first so narrative replies stay intact.
        for _ in 0..<24 {
            guard let currentSize = try? working.encodedData().count, currentSize > maxBytes else {
                return working
            }
            let overflow = currentSize - maxBytes
            var target: (elemIdx: Int, subIdx: Int, content: String)?
            for (elemIdx, element) in working.body.elements.enumerated() {
                guard case .collapsiblePanel(let panel) = element else { continue }
                for (subIdx, sub) in panel.elements.enumerated() {
                    guard case .markdown(let md) = sub, md.content.utf8.count > minPanelTargetBytes else { continue }
                    if target == nil || md.content.utf8.count > target!.content.utf8.count {
                        target = (elemIdx, subIdx, md.content)
                    }
                }
            }
            guard let hit = target,
                  case .collapsiblePanel(var panel) = working.body.elements[hit.elemIdx],
                  case .markdown(var md) = panel.elements[hit.subIdx] else {
                break
            }
            let trimBytes = max(overflow + panelEllipsis.utf8.count + 64, md.content.utf8.count / 3)
            let desiredBytes = max(minKept, md.content.utf8.count - trimBytes)
            let trimmed = trimMarkdownUTF8Prefix(md.content, maxBytes: desiredBytes) + panelEllipsis
            if trimmed == md.content { break }
            md.content = trimmed
            panel.elements[hit.subIdx] = .markdown(md)
            working.body.elements[hit.elemIdx] = .collapsiblePanel(panel)
        }

        // Pass 2: if still over budget (e.g. unsegmented 40 KB prose blob), trim largest body markdown.
        for _ in 0..<24 {
            guard let currentSize = try? working.encodedData().count, currentSize > maxBytes else {
                return working
            }
            let overflow = currentSize - maxBytes
            var target: (elemIdx: Int, content: String)?
            for (elemIdx, element) in working.body.elements.enumerated() where elemIdx > 0 {
                guard case .markdown(let md) = element,
                      md.element_id != mentionFooterElementID,
                      md.content.utf8.count > minBodyTargetBytes else { continue }
                if target == nil || md.content.utf8.count > target!.content.utf8.count {
                    target = (elemIdx, md.content)
                }
            }
            guard let hit = target,
                  case .markdown(var md) = working.body.elements[hit.elemIdx] else {
                break
            }
            let trimBytes = max(overflow + bodyEllipsis.utf8.count + 128, md.content.utf8.count / 4)
            let desiredBytes = max(minKept, md.content.utf8.count - trimBytes)
            let trimmed = trimMarkdownUTF8Prefix(md.content, maxBytes: desiredBytes) + bodyEllipsis
            if trimmed == md.content { break }
            md.content = trimmed
            working.body.elements[hit.elemIdx] = .markdown(md)
        }

        // Pass 3: last-resort drop of trailing non-footer elements (e.g. dozens of tiny panels bypassing the segmenter).
        while let currentSize = try? working.encodedData().count, currentSize > maxBytes {
            guard let dropIdx = working.body.elements.indices.reversed().first(where: { idx in
                guard idx > 0 else { return false }
                if case .markdown(let md) = working.body.elements[idx], md.element_id == mentionFooterElementID {
                    return false
                }
                if case .columnSet(let cs) = working.body.elements[idx], cs.background_style == "grey-50" {
                    return false
                }
                return true
            }) else {
                break
            }
            working.body.elements.remove(at: dropIdx)
        }

        return working
    }

    private static func trimMarkdownUTF8Prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return closeUnbalancedCodeFence(text) }
        let targetBytes = max(0, maxBytes)
        var cut = text.startIndex
        var bytes = 0
        var lastNewline: String.Index?
        while cut < text.endIndex {
            let next = text.index(after: cut)
            let chBytes = text[cut..<next].utf8.count
            if bytes + chBytes > targetBytes { break }
            if text[cut] == "\n" { lastNewline = cut }
            bytes += chBytes
            cut = next
        }
        // Prefer breaking at a newline if it retains at least 60% of the target prefix.
        let chosenCut: String.Index
        if let nl = lastNewline, text[..<nl].utf8.count >= (targetBytes * 3) / 5 {
            chosenCut = nl
        } else {
            chosenCut = cut
        }
        let prefix = String(text[..<chosenCut]).trimmingCharacters(in: .whitespacesAndNewlines)
        return closeUnbalancedCodeFence(prefix)
    }

    static func buildTerminalSegmentCardObject(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        terminalText: String,
        segmentIndex: Int = 1,
        isSealed: Bool = false,
        pendingPrompt: String? = nil,
        blockID: String = "",
        allowInboundControl: Bool = true,
        mentionOpenID: String? = nil,
        preclassifiedVisibleItems: [FeishuClassifiedCoalescedItem]? = nil,
        displayOptions: FeishuOutputDisplayOptions = .default,
        footer: String? = nil,
        cursorQuestion: CursorPendingQuestion? = nil
    ) -> [String: Any] {
        makeTerminalSegmentCard(
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            activityState: activityState,
            terminalText: terminalText,
            segmentIndex: segmentIndex,
            isSealed: isSealed,
            pendingPrompt: pendingPrompt,
            blockID: blockID,
            allowInboundControl: allowInboundControl,
            mentionOpenID: mentionOpenID,
            preclassifiedVisibleItems: preclassifiedVisibleItems,
            displayOptions: displayOptions,
            footer: footer,
            cursorQuestion: cursorQuestion
        ).toJSONObject()
    }

    static func buildTerminalSegmentCardData(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        activityState: FeishuAgentActivityState,
        terminalText: String,
        segmentIndex: Int = 1,
        isSealed: Bool = false,
        pendingPrompt: String? = nil,
        blockID: String = "",
        allowInboundControl: Bool = true,
        mentionOpenID: String? = nil,
        preclassifiedVisibleItems: [FeishuClassifiedCoalescedItem]? = nil,
        displayOptions: FeishuOutputDisplayOptions = .default,
        footer: String? = nil,
        cursorQuestion: CursorPendingQuestion? = nil
    ) throws -> Data {
        try makeTerminalSegmentCard(
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            activityState: activityState,
            terminalText: terminalText,
            segmentIndex: segmentIndex,
            isSealed: isSealed,
            pendingPrompt: pendingPrompt,
            blockID: blockID,
            allowInboundControl: allowInboundControl,
            mentionOpenID: mentionOpenID,
            preclassifiedVisibleItems: preclassifiedVisibleItems,
            displayOptions: displayOptions,
            footer: footer,
            cursorQuestion: cursorQuestion
        ).encodedData()
    }

    /// Renders interactive Feishu Card 2.0 controls for Cursor CLI's live `AskQuestion` form:
    /// direct buttons + custom-answer form for single-select, or native checkboxes + custom input
    /// inside a Card 2.0 form for multi-select, plus a Skip (`Esc`) button.
    private static func makeCursorQuestionElements(
        question: CursorPendingQuestion,
        blockID: String
    ) -> [FeishuCard20.Element] {
        var out: [FeishuCard20.Element] = []
        let cleanTitle = escapeMarkdownInline(redactSensitiveAuditPatterns(question.title))
        let cleanPrompt = escapeMarkdownInline(redactSensitiveAuditPatterns(question.prompt))
        let stepBadge = question.totalQuestions > 1
            ? " (\(question.questionIndex + 1)/\(question.totalQuestions))"
            : ""
        let multiBadge = question.allowMultiple ? " · 可多选" : ""
        let headerMD = "**❓ \(cleanTitle)\(stepBadge)**<font color='grey'>\(multiBadge)</font>\n\(cleanPrompt)"
        out.append(makeMarkdownElement(headerMD, margin: "8px 16px 4px 16px"))

        let baseValue: [String: String] = [
            "block_id": blockID,
            "question_id": question.id,
            "multi_select": question.allowMultiple ? "1" : "0",
            "option_count": "\(question.options.count)"
        ]

        if question.allowMultiple {
            var formElements: [FeishuCard20.Element] = []
            for (idx, opt) in question.options.enumerated() {
                let cleanLabel = redactSensitiveAuditPatterns(opt.label)
                formElements.append(makeCheckerElement(
                    name: "opt_\(idx)",
                    label: "\(idx + 1). \(cleanLabel)",
                    checked: opt.isSelected,
                    margin: "2px 0px 2px 0px"
                ))
            }
            formElements.append(makeInputElement(
                name: "custom_answer",
                placeholder: L("Or type a custom answer / alternative instruction…"),
                multiline: false,
                defaultValue: question.otherText,
                margin: "6px 0px 4px 0px"
            ))
            var submitVal = baseValue
            submitVal["op"] = "cursor_question_submit"
            let submitTitle = (question.questionIndex + 1 < question.totalQuestions) ? "下一题" : "提交回答"
            formElements.append(.button(makeButtonElement(
                title: submitTitle,
                type: "primary",
                value: submitVal,
                name: "cursor_q_submit_btn",
                formActionType: "submit",
                width: "fill",
                size: "medium",
                margin: "6px 0px 0px 0px"
            )))
            out.append(makeFormElement(name: "cursor_q_multi_form", elements: formElements, margin: "4px 16px 0px 16px"))
        } else {
            for (idx, opt) in question.options.enumerated() {
                var pickVal = baseValue
                pickVal["op"] = "cursor_question_pick"
                pickVal["option_index"] = "\(idx)"
                let label = FeishuTranscriptExtractor.truncateInline(
                    "\(idx + 1). \(redactSensitiveAuditPatterns(opt.label))",
                    maxLength: 72
                )
                out.append(.button(makeButtonElement(
                    title: label,
                    type: idx == 0 ? "primary" : "default",
                    value: pickVal,
                    width: "fill",
                    size: "medium",
                    margin: "4px 16px 0px 16px"
                )))
            }
            var customSubmitVal = baseValue
            customSubmitVal["op"] = "cursor_question_submit"
            let customFormElements: [FeishuCard20.Element] = [
                makeInputElement(
                    name: "custom_answer",
                    placeholder: L("Or type a custom answer / alternative instruction…"),
                    multiline: false,
                    defaultValue: question.otherText,
                    margin: "2px 0px 4px 0px"
                ),
                .button(makeButtonElement(
                    title: (question.questionIndex + 1 < question.totalQuestions) ? "发送自定义回答（下一题）" : "发送自定义回答",
                    type: "default",
                    value: customSubmitVal,
                    name: "cursor_q_custom_submit_btn",
                    formActionType: "submit",
                    width: "fill",
                    size: "small",
                    margin: "2px 0px 0px 0px"
                ))
            ]
            out.append(makeFormElement(name: "cursor_q_custom_form", elements: customFormElements, margin: "6px 16px 0px 16px"))
        }

        var skipVal = baseValue
        skipVal["op"] = "cursor_question_pick"
        skipVal["option_index"] = "skip"
        out.append(.button(makeButtonElement(
            title: "跳过 (Esc)",
            type: "default",
            value: skipVal,
            width: "fill",
            size: "small",
            margin: "4px 16px 4px 16px"
        )))
        return out
    }

    // MARK: - Session Cleared Confirmation Card

    static func makeSessionClearedCard(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        command: String,
        previousSessionName: String?,
        previousSessionID: String?,
        mentionOpenID: String? = nil,
        isLocalOrigin: Bool = false
    ) -> FeishuCard20 {
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = previousSessionName
            .map { redactSensitiveAuditPatterns($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let cleanID = previousSessionID
            .map { redactSensitiveAuditPatterns($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        var lines: [String] = []
        if !trimmedCommand.isEmpty {
            lines.append("**› \(escapeMarkdownInline(redactSensitiveAuditPatterns(trimmedCommand)))**")
        }
        let statusLine = isLocalOrigin
            ? L("Session cleared in terminal. Subsequent messages start a new conversation.")
            : L("Clear command sent to terminal. Subsequent messages start a new conversation.")
        lines.append("<font color='grey'>\(escapeMarkdownInline(statusLine))</font>")
        if let cleanName {
            lines.append("<font color='grey'>\(escapeMarkdownInline(L("Previous session")))</font>: **\(escapeMarkdownInline(cleanName))**")
        }
        if let cleanID {
            lines.append("<font color='grey'>\(escapeMarkdownInline(L("Session ID")))</font>: \(inlineCodeSpan(escapeMarkdownInline(cleanID)))")
        }

        let cleanedTab = cleanCardSubtitle(tabTitle, agentName: agentName)
        let resolvedSubtitle = cleanedTab.isEmpty ? displayPath : cleanedTab
        let summary = trimmedCommand.isEmpty
            ? "\(agentName) · \(L("Cleared"))"
            : "\(agentName) · \(trimmedCommand)"

        let card = makeCardShell(
            title: agentName,
            tagText: L("Cleared"),
            tagColor: "neutral",
            subtitleMeta: escapeMarkdownInline(resolvedSubtitle),
            summary: summary,
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: [makeMarkdownElement(lines.joined(separator: "\n"))]
        )
        return enforceEncodedByteBudget(on: card, maxBytes: maxEncodedCardBytes)
    }

    static func buildSessionClearedCardData(
        agentName: String,
        tabTitle: String,
        displayPath: String,
        command: String,
        previousSessionName: String?,
        previousSessionID: String?,
        mentionOpenID: String? = nil,
        isLocalOrigin: Bool = false
    ) throws -> Data {
        try makeSessionClearedCard(
            agentName: agentName,
            tabTitle: tabTitle,
            displayPath: displayPath,
            command: command,
            previousSessionName: previousSessionName,
            previousSessionID: previousSessionID,
            mentionOpenID: mentionOpenID,
            isLocalOrigin: isLocalOrigin
        ).encodedData()
    }

    // MARK: - Connection Ready Card

    static func makeConnectionReadyCard(
        boundAgentCount: Int = 0,
        mentionOpenID: String? = nil
    ) -> FeishuCard20 {
        let bodyText = L("Fugue is connected. Each active agent window creates a Feishu thread automatically and streams its terminal output in segments — reply inside that thread to send prompts.")
        let meta = boundAgentCount > 0
            ? L(format: "%d bound agent thread(s)", boundAgentCount)
            : ""
        return makeCardShell(
            title: "Fugue × Feishu",
            tagText: L("Connected"),
            tagColor: "green",
            subtitleMeta: meta,
            summary: "Fugue × Feishu · \(L("Connected"))",
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: [makeMarkdownElement(bodyText)]
        )
    }

    static func buildConnectionReadyCardObject(
        boundAgentCount: Int = 0,
        mentionOpenID: String? = nil
    ) -> [String: Any] {
        makeConnectionReadyCard(boundAgentCount: boundAgentCount, mentionOpenID: mentionOpenID).toJSONObject()
    }

    static func buildConnectionReadyCardData(
        boundAgentCount: Int = 0,
        mentionOpenID: String? = nil
    ) throws -> Data {
        try makeConnectionReadyCard(boundAgentCount: boundAgentCount, mentionOpenID: mentionOpenID).encodedData()
    }

    // MARK: - Session Launcher Card

    static func makeSessionLauncherCard(
        sessionOptions: [FeishuLauncherOption],
        selectedSessionValue: String,
        isNewSession: Bool,
        isNewWindow: Bool = false,
        selectedAgent: FeishuLauncherAgent,
        modelOptions: [FeishuLauncherOption],
        selectedModelValue: String,
        customModel: String,
        effortOptions: [FeishuLauncherOption],
        selectedEffortValue: String,
        supportsFastMode: Bool,
        fastMode: Bool,
        customDirectory: String,
        customSessionName: String,
        initialPrompt: String,
        relaySource: FeishuRelaySourceCardContext? = nil,
        relayRoleOptions: [FeishuLauncherOption] = [],
        selectedRelayRoleValue: String = "",
        quotedContextPreview: String? = nil,
        mentionOpenID: String? = nil
    ) -> FeishuCard20 {
        var elements: [FeishuCard20.Element] = []

        if let relaySource {
            let sourceNote = L(
                format: "Source: %@ (%@) — packages transcript, Git diff & terminal snapshot",
                relaySource.sourceAgentName,
                relaySource.sourceWorkspaceName
            )
            elements.append(makeMarkdownElement("<font color='grey'>📤 \(escapeMarkdownInline(sourceNote))</font>", margin: "2px 16px 2px 16px"))
        } else if let preview = quotedContextPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            let cleanPreview = redactSensitiveAuditPatterns(preview)
            let compactLine = cleanPreview
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .prefix(4)
                .joined(separator: " / ")
            let clipped = compactLine.count > 220 ? String(compactLine.prefix(220)) + "…" : compactLine
            elements.append(makeMarkdownElement(
                "<font color='grey'>📎 **\(escapeMarkdownInline(L("Attached quoted/forwarded context")))**\n\(escapeMarkdownInline(clipped))</font>",
                margin: "2px 16px 4px 16px"
            ))
        }

        // 1. Select or create Fugue Session
        elements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Fugue Session")))</font>", margin: "2px 16px 0px 16px"))
        elements.append(makeSelectStaticElement(
            name: "session_target",
            placeholder: L("Select Fugue Session"),
            initialOption: selectedSessionValue,
            options: sessionOptions,
            callbackValue: ["op": "launcher_select_session"],
            margin: "0px 16px 2px 16px"
        ))

        // 2. Select Coding / Partner Agent
        let agentOptions = FeishuLauncherAgent.allCases.map {
            FeishuLauncherOption(value: $0.rawValue, label: $0.optionLabel)
        }
        let agentLabel = relaySource != nil ? L("Target Agent") : L("Coding Agent")
        elements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(agentLabel))</font>", margin: "2px 16px 0px 16px"))
        elements.append(makeSelectStaticElement(
            name: "agent_target",
            placeholder: L("Select Agent"),
            initialOption: selectedAgent.rawValue,
            options: agentOptions,
            callbackValue: ["op": "launcher_select_agent"],
            margin: "0px 16px 2px 16px"
        ))

        // 3. Select Model
        elements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Model")))</font>", margin: "2px 16px 0px 16px"))
        elements.append(makeSelectStaticElement(
            name: "model_target",
            placeholder: L("Select Model"),
            initialOption: selectedModelValue,
            options: modelOptions,
            callbackValue: ["op": "launcher_select_model"],
            margin: "0px 16px 2px 16px"
        ))

        // 4. Leaf parameters + Submit button inside `form`
        var formElements: [FeishuCard20.Element] = []

        if isNewSession || isNewWindow {
            let sectionTitle = isNewWindow ? L("New Window Directory & Name") : L("New Session Directory & Name")
            formElements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(sectionTitle))</font>", margin: "0px"))
            formElements.append(makeInputElement(
                name: "custom_cwd",
                placeholder: L("Working directory (e.g. ~/repos/Fugue)"),
                multiline: false,
                defaultValue: customDirectory
            ))
            formElements.append(makeInputElement(
                name: "session_name",
                placeholder: L("Session name (optional, leave blank for auto)"),
                multiline: false,
                defaultValue: customSessionName
            ))
        }

        if selectedModelValue == FeishuAgentModelCatalog.customModelSentinel {
            formElements.append(makeInputElement(
                name: "custom_model",
                placeholder: L("Enter custom model ID (e.g. claude-opus-5-5)"),
                multiline: false,
                defaultValue: customModel
            ))
        }

        if relaySource != nil && !relayRoleOptions.isEmpty {
            formElements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Handoff Role")))</font>", margin: "0px"))
            formElements.append(makeSelectStaticElement(
                name: "relay_role",
                placeholder: L("Handoff Role"),
                initialOption: selectedRelayRoleValue,
                options: relayRoleOptions,
                callbackValue: nil
            ))
        }

        if !effortOptions.isEmpty {
            formElements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Reasoning Effort")))</font>", margin: "0px"))
            formElements.append(makeSelectStaticElement(
                name: "effort",
                placeholder: L("Select Reasoning Effort"),
                initialOption: selectedEffortValue,
                options: effortOptions,
                callbackValue: nil
            ))
        }

        if supportsFastMode {
            formElements.append(makeCheckerElement(
                name: "fast_mode",
                label: L("⚡ Fast Mode (priority inference)"),
                checked: fastMode
            ))
        }

        let cleanInitialPrompt = redactSensitiveAuditPatterns(initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines))
        let promptLabel = relaySource != nil ? L("Handoff Instruction") : L("Initial Prompt")
        let promptPlaceholder = relaySource != nil
            ? L("Optional handoff focus or extra instructions…")
            : L("Initial prompt (optional — leave blank to launch only)")
        formElements.append(makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(promptLabel))</font>", margin: "0px"))
        formElements.append(makeInputElement(
            name: "prompt",
            placeholder: promptPlaceholder,
            multiline: true,
            defaultValue: cleanInitialPrompt
        ))

        let submitTitle: String
        if relaySource != nil {
            submitTitle = "🚀 \(L("Start Agent Relay"))"
        } else {
            submitTitle = !cleanInitialPrompt.isEmpty ? L("Create & Send") : L("Create & Open Thread")
        }
        formElements.append(.button(makeButtonElement(
            title: submitTitle,
            type: "primary_filled",
            value: ["op": "launcher_submit"],
            name: "launcher_submit_btn",
            formActionType: "submit"
        )))

        elements.append(makeFormElement(name: "launcher_form", elements: formElements, margin: "2px 16px 0px 16px"))
        elements.append(.button(makeButtonElement(
            title: L("Cancel"),
            type: "default",
            value: ["op": "launcher_cancel"],
            margin: "2px 16px 0px 16px"
        )))

        if let relaySource {
            let fromTag = L(format: "From %@", relaySource.sourceAgentName)
            let subtitle = relaySource.sourceDisplayPath.isEmpty
                ? escapeMarkdownInline(relaySource.sourceWorkspaceName)
                : escapeMarkdownInline("\(relaySource.sourceWorkspaceName) · \(relaySource.sourceDisplayPath)")
            return makeCardShell(
                title: "⇄ \(L("Agent Relay"))",
                tagText: fromTag,
                tagColor: "blue",
                subtitleMeta: subtitle,
                summary: "⇄ \(L("Agent Relay")) · \(fromTag)",
                footer: nil,
                mentionOpenID: mentionOpenID,
                elements: elements
            )
        }

        return makeCardShell(
            title: L("New Session"),
            tagText: L("Launcher"),
            tagColor: "blue",
            subtitleMeta: "Fugue × Feishu",
            summary: L("New Session"),
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: elements
        )
    }

    static func buildSessionLauncherCardObject(
        sessionOptions: [FeishuLauncherOption],
        selectedSessionValue: String,
        isNewSession: Bool,
        isNewWindow: Bool = false,
        selectedAgent: FeishuLauncherAgent,
        modelOptions: [FeishuLauncherOption],
        selectedModelValue: String,
        customModel: String,
        effortOptions: [FeishuLauncherOption],
        selectedEffortValue: String,
        supportsFastMode: Bool,
        fastMode: Bool,
        customDirectory: String,
        customSessionName: String,
        initialPrompt: String,
        relaySource: FeishuRelaySourceCardContext? = nil,
        relayRoleOptions: [FeishuLauncherOption] = [],
        selectedRelayRoleValue: String = "",
        quotedContextPreview: String? = nil,
        mentionOpenID: String? = nil
    ) -> [String: Any] {
        makeSessionLauncherCard(
            sessionOptions: sessionOptions,
            selectedSessionValue: selectedSessionValue,
            isNewSession: isNewSession,
            isNewWindow: isNewWindow,
            selectedAgent: selectedAgent,
            modelOptions: modelOptions,
            selectedModelValue: selectedModelValue,
            customModel: customModel,
            effortOptions: effortOptions,
            selectedEffortValue: selectedEffortValue,
            supportsFastMode: supportsFastMode,
            fastMode: fastMode,
            customDirectory: customDirectory,
            customSessionName: customSessionName,
            initialPrompt: initialPrompt,
            relaySource: relaySource,
            relayRoleOptions: relayRoleOptions,
            selectedRelayRoleValue: selectedRelayRoleValue,
            quotedContextPreview: quotedContextPreview,
            mentionOpenID: mentionOpenID
        ).toJSONObject()
    }

    // MARK: - Share Topic Picker Card

    static func makeShareTopicPickerCard(
        agentName: String,
        workspaceName: String,
        displayPath: String,
        blockID: String,
        groupOptions: [FeishuLauncherOption],
        selectedGroupValue: String,
        mentionOpenID: String? = nil
    ) -> FeishuCard20 {
        var elements: [FeishuCard20.Element] = [
            makeMarkdownElement(
                "<font color='grey'>📂 \(escapeMarkdownInline(displayPath))\n\(escapeMarkdownInline(L("Publish a live topic card in the selected Feishu group and migrate real-time terminal streaming there.")))</font>"
            )
        ]

        let formElements: [FeishuCard20.Element] = [
            makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Target Feishu Group")))</font>", margin: "0px"),
            makeSelectStaticElement(
                name: "target_chat_id",
                placeholder: L("Select Feishu Group"),
                initialOption: selectedGroupValue,
                options: groupOptions,
                callbackValue: nil
            ),
            makeCheckerElement(
                name: "grant_group_talk",
                label: L("Allow members in that group to send prompts in this thread (L1, no shell write)"),
                checked: false
            ),
            .button(makeButtonElement(
                title: "📤 \(L("Share & Bind to Group"))",
                type: "primary_filled",
                value: ["op": "share_topic_submit", "block": blockID],
                name: "share_submit_btn",
                formActionType: "submit"
            ))
        ]

        elements.append(makeFormElement(name: "share_topic_form", elements: formElements, margin: "4px 16px 0px 16px"))
        elements.append(.button(makeButtonElement(
            title: L("Cancel"),
            type: "default",
            value: ["op": "share_topic_cancel", "block": blockID],
            margin: "2px 16px 0px 16px"
        )))

        return makeCardShell(
            title: "📤 \(L("Share Topic to Group"))",
            tagText: agentName,
            tagColor: "blue",
            subtitleMeta: escapeMarkdownInline(workspaceName),
            summary: "📤 \(L("Share Topic to Group")) · \(agentName)",
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: elements
        )
    }

    static func buildShareTopicPickerCardData(
        agentName: String,
        workspaceName: String,
        displayPath: String,
        blockID: String,
        groupOptions: [FeishuLauncherOption],
        selectedGroupValue: String,
        mentionOpenID: String? = nil
    ) throws -> Data {
        try makeShareTopicPickerCard(
            agentName: agentName,
            workspaceName: workspaceName,
            displayPath: displayPath,
            blockID: blockID,
            groupOptions: groupOptions,
            selectedGroupValue: selectedGroupValue,
            mentionOpenID: mentionOpenID
        ).encodedData()
    }

    // MARK: - Group Bind Picker Card

    /// `/bind` in a flat group: pick the terminal tab the group sends its messages to.
    static func makeGroupBindPickerCard(
        groupName: String,
        chatID: String,
        paneOptions: [FeishuLauncherOption],
        selectedPaneValue: String,
        mentionOpenID: String? = nil
    ) -> FeishuCard20 {
        var elements: [FeishuCard20.Element] = [
            makeMarkdownElement(
                "<font color='grey'>\(escapeMarkdownInline(L("Messages to the bot in this group will go to the selected terminal tab, and its output will appear here.")))</font>"
            )
        ]
        let formElements: [FeishuCard20.Element] = [
            makeMarkdownElement("<font color='grey'>\(escapeMarkdownInline(L("Terminal Tab")))</font>", margin: "0px"),
            makeSelectStaticElement(
                name: "target_pane",
                placeholder: L("Select Terminal Tab"),
                initialOption: selectedPaneValue,
                options: paneOptions,
                callbackValue: nil
            ),
            .button(makeButtonElement(
                title: "📌 \(L("Bind This Group"))",
                type: "primary_filled",
                value: ["op": "group_bind_submit", "chat": chatID],
                name: "group_bind_submit_btn",
                formActionType: "submit"
            ))
        ]
        elements.append(makeFormElement(name: "group_bind_form", elements: formElements, margin: "4px 16px 0px 16px"))
        elements.append(.button(makeButtonElement(
            title: L("Cancel"),
            type: "default",
            value: ["op": "group_bind_cancel", "chat": chatID],
            margin: "2px 16px 0px 16px"
        )))
        return makeCardShell(
            title: "📌 \(L("Bind Group to Terminal Tab"))",
            tagText: L("Flat chat"),
            tagColor: "blue",
            subtitleMeta: escapeMarkdownInline(groupName),
            summary: "📌 \(L("Bind Group to Terminal Tab"))",
            footer: nil,
            mentionOpenID: mentionOpenID,
            elements: elements
        )
    }

    static func buildGroupBindPickerCardData(
        groupName: String,
        chatID: String,
        paneOptions: [FeishuLauncherOption],
        selectedPaneValue: String,
        mentionOpenID: String? = nil
    ) throws -> Data {
        try makeGroupBindPickerCard(
            groupName: groupName,
            chatID: chatID,
            paneOptions: paneOptions,
            selectedPaneValue: selectedPaneValue,
            mentionOpenID: mentionOpenID
        ).encodedData()
    }

    // MARK: - Launcher Status Card

    static func makeLauncherStatusCard(
        title: String,
        tagText: String,
        tagColor: String,
        subtitleMeta: String = "Fugue × Feishu",
        bodyMarkdown: String,
        mentionOpenID: String? = nil,
        maxTitleLength: Int = maxHeaderTitleLength
    ) -> FeishuCard20 {
        makeCardShell(
            title: title,
            tagText: tagText,
            tagColor: tagColor,
            subtitleMeta: escapeMarkdownInline(subtitleMeta),
            summary: "\(title) · \(tagText)",
            footer: nil,
            mentionOpenID: mentionOpenID,
            maxTitleLength: maxTitleLength,
            elements: [makeMarkdownElement(redactSecrets(bodyMarkdown))]
        )
    }

    static func buildLauncherStatusCardObject(
        title: String,
        tagText: String,
        tagColor: String,
        subtitleMeta: String = "Fugue × Feishu",
        bodyMarkdown: String,
        mentionOpenID: String? = nil,
        maxTitleLength: Int = maxHeaderTitleLength
    ) -> [String: Any] {
        makeLauncherStatusCard(
            title: title,
            tagText: tagText,
            tagColor: tagColor,
            subtitleMeta: subtitleMeta,
            bodyMarkdown: bodyMarkdown,
            mentionOpenID: mentionOpenID,
            maxTitleLength: maxTitleLength
        ).toJSONObject()
    }

    static func buildLauncherStatusCardData(
        title: String,
        tagText: String,
        tagColor: String,
        subtitleMeta: String = "Fugue × Feishu",
        bodyMarkdown: String,
        mentionOpenID: String? = nil,
        maxTitleLength: Int = maxHeaderTitleLength
    ) throws -> Data {
        try makeLauncherStatusCard(
            title: title,
            tagText: tagText,
            tagColor: tagColor,
            subtitleMeta: subtitleMeta,
            bodyMarkdown: bodyMarkdown,
            mentionOpenID: mentionOpenID,
            maxTitleLength: maxTitleLength
        ).encodedData()
    }

    // MARK: - Card JSON 2.0 Primitives

    private static func makeCardShell(
        title: String,
        tagText: String,
        tagColor: String,
        subtitleMeta: String,
        summary: String,
        footer: String?,
        mentionOpenID: String? = nil,
        maxTitleLength: Int = maxHeaderTitleLength,
        elements: [FeishuCard20.Element]
    ) -> FeishuCard20 {
        let safeTitle = redactSecrets(title)
        let safeSubtitle = redactSecrets(subtitleMeta)
        let safeSummary = redactSecrets(summary)

        var headerLine = "<font color='mm_ink'>**\(escapeMarkdownInline(String(safeTitle.prefix(maxTitleLength))))**</font>  <text_tag color='\(tagColor)'>\(escapeMarkdownInline(tagText))</text_tag>"
        if !safeSubtitle.isEmpty {
            headerLine += "  <font color='grey'>\(safeSubtitle)</font>"
        }

        var bodyElements: [FeishuCard20.Element] = [
            .markdown(FeishuCard20.MarkdownElement(
                content: headerLine,
                margin: "14px 16px 2px 16px"
            ))
        ]
        bodyElements.append(contentsOf: elements)

        let hasMentionFooter: Bool
        if let validMentionOpenID = sanitizedMentionOpenID(mentionOpenID) {
            bodyElements.append(.hr(FeishuCard20.HRElement(margin: "2px 16px 0px 16px")))
            bodyElements.append(.markdown(FeishuCard20.MarkdownElement(
                element_id: mentionFooterElementID,
                content: "<font color='grey'>\(L(format: "Sent to: %@", "<at id=\(validMentionOpenID)></at>"))</font>",
                text_size: "notation",
                margin: "0px 16px 0px 16px"
            )))
            hasMentionFooter = true
        } else {
            hasMentionFooter = false
        }

        let hasFooter: Bool
        if let footer, !footer.isEmpty {
            bodyElements.append(makeContextFooterElement(footer))
            hasFooter = true
        } else {
            hasFooter = false
        }

        let bottomPadding: String
        if hasFooter {
            bottomPadding = "0px"
        } else if hasMentionFooter {
            bottomPadding = "0px 0px 8px 0px"
        } else {
            bottomPadding = "0px 0px 14px 0px"
        }

        return FeishuCard20(
            config: FeishuCard20.Config(
                summary: FeishuCard20.Config.Summary(content: String(safeSummary.prefix(200)))
            ),
            body: FeishuCard20.Body(
                padding: bottomPadding,
                elements: bodyElements
            )
        )
    }

    private static func makeMarkdownElement(_ content: String, margin: String = "2px 16px 0px 16px") -> FeishuCard20.Element {
        .markdown(FeishuCard20.MarkdownElement(content: content, margin: margin))
    }

    private static func makeFormElement(
        name: String,
        elements: [FeishuCard20.Element],
        margin: String = "4px 16px 0px 16px"
    ) -> FeishuCard20.Element {
        .form(FeishuCard20.FormElement(name: name, margin: margin, elements: elements))
    }

    private static func makeInputElement(
        name: String,
        placeholder: String,
        multiline: Bool,
        defaultValue: String? = nil,
        margin: String = "0px"
    ) -> FeishuCard20.Element {
        .input(FeishuCard20.InputElement(
            name: name,
            input_type: multiline ? "multiline_text" : "text",
            margin: margin,
            placeholder: FeishuCard20.PlainText(content: placeholder),
            rows: multiline ? 2 : nil,
            auto_resize: multiline ? true : nil,
            max_rows: multiline ? 6 : nil,
            default_value: (defaultValue?.isEmpty == false) ? defaultValue : nil
        ))
    }

    private static func makeSelectStaticElement(
        name: String,
        placeholder: String,
        initialOption: String?,
        options: [FeishuLauncherOption],
        callbackValue: [String: String]?,
        margin: String = "0px"
    ) -> FeishuCard20.Element {
        let behaviors: [FeishuCard20.Behavior] = (callbackValue?.isEmpty == false)
            ? [.callback(callbackValue!)]
            : []
        let resolvedInitial = initialOption.flatMap { candidate in
            options.contains(where: { $0.value == candidate }) ? candidate : nil
        }
        return .selectStatic(FeishuCard20.SelectStaticElement(
            name: name,
            behaviors: behaviors,
            margin: margin,
            placeholder: FeishuCard20.PlainText(content: placeholder),
            options: options.map { item in
                FeishuCard20.SelectOption(
                    text: FeishuCard20.PlainText(content: String(item.label.prefix(80))),
                    value: item.value
                )
            },
            initial_option: resolvedInitial
        ))
    }

    private static func makeCheckerElement(
        name: String,
        label: String,
        checked: Bool,
        margin: String = "0px"
    ) -> FeishuCard20.Element {
        .checker(FeishuCard20.CheckerElement(
            name: name,
            text: FeishuCard20.PlainText(content: label),
            checked: checked,
            margin: margin
        ))
    }

    private static func makeButtonElement(
        title: String,
        type: String,
        value: [String: String],
        name: String? = nil,
        formActionType: String? = nil,
        width: String = "fill",
        size: String = "medium",
        margin: String = "0px"
    ) -> FeishuCard20.ButtonElement {
        FeishuCard20.ButtonElement(
            text: FeishuCard20.PlainText(content: title),
            type: type,
            width: width,
            size: size,
            margin: margin,
            behaviors: [.callback(value)],
            name: (name?.isEmpty == false) ? name : nil,
            form_action_type: (formActionType?.isEmpty == false) ? formActionType : nil
        )
    }

    private static func makeOpenURLButtonElement(
        title: String,
        type: String,
        url: String,
        width: String = "default",
        size: String = "small",
        margin: String = "0px"
    ) -> FeishuCard20.ButtonElement {
        FeishuCard20.ButtonElement(
            text: FeishuCard20.PlainText(content: title),
            type: type,
            width: width,
            size: size,
            margin: margin,
            behaviors: [.openURL(url)]
        )
    }

    private static func makeHorizontalButtonRowElement(
        _ buttons: [FeishuCard20.ButtonElement],
        margin: String = "4px 16px 0px 16px"
    ) -> FeishuCard20.Element {
        .columnSet(FeishuCard20.ColumnSetElement(
            horizontal_spacing: "8px",
            margin: margin,
            columns: buttons.map { button in
                FeishuCard20.Column(width: "auto", elements: [.button(button)])
            }
        ))
    }

    private static func makeContextFooterElement(_ text: String) -> FeishuCard20.Element {
        .columnSet(FeishuCard20.ColumnSetElement(
            background_style: "grey-50",
            margin: "8px 0px 0px 0px",
            columns: [
                FeishuCard20.Column(
                    width: "weighted",
                    weight: 1,
                    elements: [
                        .markdown(FeishuCard20.MarkdownElement(
                            content: "<font color='grey'>\(escapeMarkdownInline(text))</font>",
                            text_size: "small",
                            margin: "8px 16px 8px 16px"
                        ))
                    ]
                )
            ]
        ))
    }

    // MARK: - Direct Card Canvas Formatting, Safe Fence, DLP Audit Sanitization & Clipping Helpers

    private static let uuidTokenRegex: NSRegularExpression = compileStaticRegex(
        #"^[0-9a-fA-F]{6,}(?:-[0-9a-fA-F]{2,})+(?:\.{2,3}|…)?$"#
    )
    /// Every agent's startup banner headline (`AgentScreenChrome.startupBanners`).
    static var startupBannerHeadlineRegex: NSRegularExpression? { FeishuTerminalOutputSegmenter.startupBannerHeadlineRegex }
    static var treeSublineRegex: NSRegularExpression { FeishuTerminalOutputSegmenter.treeSublineRegex }
    static let workedDurationRegex: NSRegularExpression = compileStaticRegex(
        #"^[✻✳·•\s]*(?:Worked|Cooked|Baked|Churned|Brewed|Crunched|Sautéed|Thought)\s+for\s+\d+"#,
        options: [.caseInsensitive]
    )
    private static let indentedMenuRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:[❯>▶*\-]\s*)?[0-9]+[\.\)]\s"#
    )

    static func matchesRegex(_ text: String, _ regex: NSRegularExpression?) -> Bool {
        FeishuTerminalOutputSegmenter.matchesRegex(text, regex)
    }

    /// Strips noisy session UUIDs, redundant agent names, and pipe separators from window/tab titles
    /// so card headers stay on a single crisp line (e.g. `"Test | Fugue | 01a1c98b-24ad-..."` -> `"Test · Fugue"`).
    static func cleanCardSubtitle(_ raw: String, agentName: String) -> String {
        FeishuTranscriptExtractor.truncateInline(cardSubtitleText(raw, agentName: agentName), maxLength: 42)
    }

    /// The session name a topic card shows, untruncated: the tab title, or the workspace name when the
    /// tab title only names the agent. Empty while neither says more than the agent's name.
    static func sessionDisplayName(
        tabTitle: String,
        workspaceName: String,
        agentName: String,
        preserveExactTabTitle: Bool = false
    ) -> String {
        if preserveExactTabTitle || SessionClearTabNaming.isPlaceholderLabel(tabTitle) {
            return tabTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let fromTab = cardSubtitleText(tabTitle, agentName: agentName)
        return fromTab.isEmpty ? cardSubtitleText(workspaceName, agentName: agentName) : fromTab
    }

    static func cardSubtitleText(_ raw: String, agentName: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lowerAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = trimmed.replacingOccurrences(of: " | ", with: "|")
        let tokens = normalized
            .components(separatedBy: CharacterSet(charactersIn: "|"))
            .flatMap { $0.components(separatedBy: " · ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { token in
                guard !token.isEmpty else { return false }
                if token.lowercased() == lowerAgent { return false }
                if matchesRegex(token, uuidTokenRegex) {
                    return false
                }
                return true
            }
        return tokens.joined(separator: " · ")
    }

    private static func normalizeVisibleItemsForDisplay(
        _ items: [FeishuClassifiedCoalescedItem]
    ) -> [FeishuClassifiedCoalescedItem] {
        items.compactMap { item in
            switch item {
            case .toolBatch:
                return item
            case .block(var block):
                guard block.category == .thinking else { return item }
                let substantive = FeishuOutputClassifier.substantiveThinkingLines(in: block)
                guard !substantive.isEmpty else { return nil }
                block.lines = substantive
                return .block(block)
            }
        }
    }

    private static func buildCardPreviewSummary(
        agentName: String,
        visibleItems: [FeishuClassifiedCoalescedItem],
        fallbackPrompt: String?,
        emptyPlaceholder: String
    ) -> String {
        var lastNarrativeOrPrompt: String?
        var lastFencedCodeLine: String?
        var lastToolSummary: String?
        var lastThinkingSummary: String?
        var lastUserPrompt: String?

        for item in visibleItems {
            switch item {
            case .block(let block):
                switch block.category {
                case .narrative, .interactivePrompt:
                    var inCodeFence = false
                    for raw in block.lines {
                        let candidate = stripOuterVerticalBoxBars(raw)
                            .trimmingCharacters(in: .whitespaces)
                        if candidate.hasPrefix("```") || candidate.hasPrefix("~~~") {
                            inCodeFence.toggle()
                            continue
                        }
                        guard !candidate.isEmpty,
                              !isCardDividerLine(candidate),
                              !isBoxFrameBorderLine(candidate) else {
                            continue
                        }
                        if inCodeFence {
                            lastFencedCodeLine = candidate
                        } else {
                            lastNarrativeOrPrompt = candidate
                        }
                    }

                case .thinking:
                    for raw in FeishuOutputClassifier.substantiveThinkingLines(in: block) {
                        let candidate = raw.trimmingCharacters(in: .whitespaces)
                        if !candidate.isEmpty {
                            lastThinkingSummary = candidate
                        }
                    }

                case .userPrompt:
                    if let first = block.lines.first {
                        let normalized = FeishuOutputClassifier.normalizePromptFirstLine(first)
                        let body = normalized.hasPrefix("› ")
                            ? String(normalized.dropFirst(2))
                            : normalized
                        if !body.isEmpty {
                            lastUserPrompt = body
                        }
                    }

                case .startupBanner, .timingMeta, .chromeNoise, .toolCall:
                    continue
                }

            case .toolBatch(_, _, let foldedTitle):
                let cleanTitle = foldedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanTitle.isEmpty {
                    lastToolSummary = cleanTitle
                }
            }
        }

        let fallbackCleanPrompt = fallbackPrompt?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let previewLine = lastNarrativeOrPrompt
            ?? lastToolSummary
            ?? lastThinkingSummary
            ?? lastUserPrompt
            ?? lastFencedCodeLine
            ?? ((fallbackCleanPrompt?.isEmpty == false)
                ? redactSensitiveAuditPatterns(fallbackCleanPrompt!)
                : emptyPlaceholder)
        return "\(agentName): \(FeishuTranscriptExtractor.truncateInline(previewLine, maxLength: 160))"
    }

    /// Converts terminal segment text into native Card 2.0 elements (`markdown` + native collapsed
    /// `collapsible_panel` for consecutive tool batches) strictly in chronological order.
    static func makeDirectTerminalBodyElements(
        _ terminalText: String,
        displayOptions: FeishuOutputDisplayOptions = .default
    ) -> [[String: Any]] {
        let rawLines = terminalText.components(separatedBy: "\n")
        let classified = FeishuOutputClassifier.classifyNormalizedLines(rawLines)
        let visibleItems = normalizeVisibleItemsForDisplay(
            classified.coalescedItems(hiding: displayOptions.hiddenCategories)
        )
        return makeDirectTerminalBodyElements(
            from: visibleItems,
            emptyPlaceholder: L("(Waiting for agent terminal output…)")
        )
    }

    static func makeDirectTerminalBodyElements(
        from visibleItems: [FeishuClassifiedCoalescedItem],
        emptyPlaceholder: String
    ) -> [[String: Any]] {
        makeDirectTerminalBodyCardElements(from: visibleItems, emptyPlaceholder: emptyPlaceholder)
            .map { $0.toJSONObject() }
    }

    private static func makeDirectTerminalBodyCardElements(
        from visibleItems: [FeishuClassifiedCoalescedItem],
        emptyPlaceholder: String
    ) -> [FeishuCard20.Element] {
        guard !visibleItems.isEmpty else {
            return [makeMarkdownElement("<font color='grey'>\(emptyPlaceholder)</font>")]
        }

        var elements: [FeishuCard20.Element] = []
        var pendingMarkdownChunks: [String] = []
        var bannerBuffer: [String] = []

        func flushBannerBuffer() {
            guard !bannerBuffer.isEmpty else { return }
            let sanitized = bannerBuffer.prefix(4).compactMap { line -> String? in
                let unboxed = stripOuterVerticalBoxBars(line)
                guard !unboxed.isEmpty else { return nil }
                return sanitizeBannerItem(unboxed)
            }
            bannerBuffer.removeAll(keepingCapacity: true)
            if !sanitized.isEmpty {
                pendingMarkdownChunks.append("<font color='grey'>\(sanitized.joined(separator: " · "))</font>")
            }
        }

        func flushPendingMarkdown() {
            flushBannerBuffer()
            guard !pendingMarkdownChunks.isEmpty else { return }
            let joined = closeUnbalancedCodeFence(pendingMarkdownChunks.joined(separator: "\n\n"))
            pendingMarkdownChunks.removeAll(keepingCapacity: true)
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                elements.append(makeMarkdownElement(joined))
            }
        }

        for item in visibleItems {
            switch item {
            case .block(let block):
                switch block.category {
                case .startupBanner:
                    bannerBuffer.append(contentsOf: block.lines)

                case .userPrompt:
                    flushBannerBuffer()
                    if let rawFirst = block.lines.first {
                        let normalized = FeishuOutputClassifier.normalizePromptFirstLine(rawFirst)
                        if !normalized.isEmpty {
                            let body = normalized.hasPrefix("› ")
                                ? String(normalized.dropFirst(2))
                                : (normalized == "›" ? "" : normalized)
                            if body.isEmpty {
                                pendingMarkdownChunks.append("›")
                            } else {
                                pendingMarkdownChunks.append("**› \(escapeMarkdownInline(body))**")
                            }
                        }
                    }

                case .narrative, .interactivePrompt:
                    flushBannerBuffer()
                    let formattedBlock = formatDirectBlockLines(block.lines)
                    if !formattedBlock.isEmpty {
                        pendingMarkdownChunks.append(formattedBlock)
                    }

                case .thinking:
                    flushBannerBuffer()
                    let substantive = FeishuOutputClassifier.substantiveThinkingLines(in: block)
                    let formattedThinking = formatDirectBlockLines(substantive)
                    if !formattedThinking.isEmpty {
                        pendingMarkdownChunks.append(formattedThinking)
                    }

                case .timingMeta, .chromeNoise, .toolCall:
                    continue
                }

            case .toolBatch(_, let toolBlocks, let foldedTitle):
                flushPendingMarkdown()
                let panelContent = formatToolBatchMarkdown(toolBlocks)
                guard !panelContent.isEmpty else { continue }
                elements.append(makeCollapsibleToolPanelElement(title: foldedTitle, contentMarkdown: panelContent))
            }
        }

        flushPendingMarkdown()

        return elements.isEmpty
            ? [makeMarkdownElement("<font color='grey'>\(emptyPlaceholder)</font>")]
            : elements
    }

    private static func makeCollapsibleToolPanelElement(
        title: String,
        contentMarkdown: String,
        margin: String = "2px 16px 4px 16px"
    ) -> FeishuCard20.Element {
        .collapsiblePanel(FeishuCard20.CollapsiblePanelElement(
            margin: margin,
            header: FeishuCard20.CollapsibleHeader(
                title: FeishuCard20.CollapsibleHeader.MarkdownTitle(
                    content: "<font color='grey'>\(escapeMarkdownInline(title))</font>"
                ),
                icon: FeishuCard20.StandardIcon(
                    token: "down-small-ccm_outlined",
                    color: "grey",
                    size: "14px 14px"
                )
            ),
            border: FeishuCard20.Border(color: "grey", corner_radius: "6px"),
            elements: [
                .markdown(FeishuCard20.MarkdownElement(
                    content: contentMarkdown,
                    text_size: "notation",
                    margin: "0px"
                ))
            ]
        ))
    }

    private static func formatToolBatchMarkdown(_ toolBlocks: [FeishuClassifiedBlock]) -> String {
        var outLines: [String] = []
        let explicitMarkers = ["⏺", "●", "• ", "✓ ", "✗ ", "▸ ", "⚙ ", "🔧 ", "→ "]

        for block in toolBlocks {
            var inCodeFence = false
            var activeFenceMarker = "```"
            var fenceIndent = 0

            for (idx, line) in block.lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    let markerChar: Character = trimmed.hasPrefix("```") ? "`" : "~"
                    let runLen = trimmed.prefix { $0 == markerChar }.count
                    let marker = String(repeating: String(markerChar), count: max(3, runLen))
                    if !inCodeFence {
                        inCodeFence = true
                        activeFenceMarker = marker
                        fenceIndent = line.prefix { $0 == " " }.count
                        outLines.append(trimmed)
                    } else if trimmed.hasPrefix(activeFenceMarker) {
                        inCodeFence = false
                        fenceIndent = 0
                        outLines.append(trimmed)
                    } else {
                        outLines.append(unindentCodeFenceLine(line, maxSpaces: fenceIndent))
                    }
                    continue
                }
                if inCodeFence {
                    outLines.append(unindentCodeFenceLine(line, maxSpaces: fenceIndent))
                    continue
                }
                if isBoxFrameBorderLine(trimmed) || isCardDividerLine(trimmed) {
                    continue
                }

                if idx == 0 {
                    let direct = formatDirectCardLine(line)
                    if direct.hasPrefix("▸ ") {
                        outLines.append(direct)
                        continue
                    }
                    var matchedPrefix = false
                    for prefix in explicitMarkers where trimmed.hasPrefix(prefix) {
                        let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                        if !body.isEmpty {
                            outLines.append("▸ \(inlineCodeSpan(body))")
                            matchedPrefix = true
                        }
                        break
                    }
                    if !matchedPrefix && !trimmed.isEmpty {
                        outLines.append("▸ \(inlineCodeSpan(trimmed))")
                    }
                } else {
                    let formatted = formatDirectCardLine(line)
                    if !formatted.isEmpty {
                        outLines.append(formatted)
                    }
                }
            }
            if inCodeFence {
                outLines.append(activeFenceMarker)
            }
        }

        return closeUnbalancedCodeFence(outLines.joined(separator: "\n"))
    }

    private static func formatDirectBlockLines(_ rawLines: [String]) -> String {
        var section: [String] = []
        var inCodeFence = false
        var activeFenceMarker = "```"
        var fenceIndent = 0
        var needBlankAfterFence = false

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let markerChar: Character = trimmed.hasPrefix("```") ? "`" : "~"
                let runLen = trimmed.prefix { $0 == markerChar }.count
                let marker = String(repeating: String(markerChar), count: max(3, runLen))
                if !inCodeFence {
                    if let last = section.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                        section.append("")
                    }
                    inCodeFence = true
                    activeFenceMarker = marker
                    fenceIndent = line.prefix { $0 == " " }.count
                    needBlankAfterFence = false
                    section.append(trimmed)
                } else if trimmed.hasPrefix(activeFenceMarker) {
                    inCodeFence = false
                    fenceIndent = 0
                    section.append(trimmed)
                    needBlankAfterFence = true
                } else {
                    section.append(unindentCodeFenceLine(line, maxSpaces: fenceIndent))
                }
                continue
            }

            if inCodeFence {
                section.append(unindentCodeFenceLine(line, maxSpaces: fenceIndent))
                continue
            }

            if isBoxFrameBorderLine(trimmed) || isCardDividerLine(trimmed) {
                continue
            }

            if needBlankAfterFence {
                if !trimmed.isEmpty {
                    section.append("")
                }
                needBlankAfterFence = false
            }

            let formatted = formatDirectCardLine(line)
            if formatted.isEmpty {
                if let last = section.last, !last.isEmpty {
                    section.append("")
                }
            } else {
                section.append(formatted)
            }
        }

        if inCodeFence {
            section.append(activeFenceMarker)
        }

        var s = 0
        var e = section.count
        while s < e && section[s].trimmingCharacters(in: .whitespaces).isEmpty { s += 1 }
        while e > s && section[e - 1].trimmingCharacters(in: .whitespaces).isEmpty { e -= 1 }
        guard s < e else { return "" }
        return closeUnbalancedCodeFence(section[s..<e].joined(separator: "\n"))
    }

    private static func sanitizeBannerItem(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix(">") {
            text = "›" + String(text.dropFirst())
        }
        return escapeMarkdownInline(text)
    }

    private static func stripOuterVerticalBoxBars(_ raw: String) -> String {
        var inner = raw.trimmingCharacters(in: .whitespaces)
        if let first = inner.first, first == "│" || first == "┃" {
            inner = String(inner.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if let last = inner.last, last == "│" || last == "┃" {
            inner = String(inner.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return inner
    }

    private static func unindentCodeFenceLine(_ line: String, maxSpaces: Int) -> String {
        guard maxSpaces > 0 else { return line }
        var idx = line.startIndex
        var removed = 0
        while idx < line.endIndex && removed < maxSpaces && line[idx] == " " {
            idx = line.index(after: idx)
            removed += 1
        }
        return removed == 0 ? line : String(line[idx...])
    }

    private static func inlineCodeSpan(_ text: String) -> String {
        var maxRun = 0
        var current = 0
        for ch in text {
            if ch == "`" {
                current += 1
                if current > maxRun { maxRun = current }
            } else {
                current = 0
            }
        }
        let ticks = String(repeating: "`", count: maxRun + 1)
        let pad = (text.hasPrefix("`") || text.hasSuffix("`")) ? " " : ""
        return "\(ticks)\(pad)\(text)\(pad)\(ticks)"
    }

    private static func formatDirectCardLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }

        // 1. User prompt lines (`> ...`, `❯ ...`, `› ...`) and `>_` logos — prevent CommonMark `>` blockquote (`引用文字`).
        if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
            if line.hasPrefix("> ") || line.hasPrefix("❯ ") || line.hasPrefix("› ") {
                let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? "›" : "**› \(rest)**"
            }
            if trimmed == ">" || trimmed == "❯" || trimmed == "›" {
                return "›"
            }
            if line.hasPrefix(">") {
                return "›" + String(line.dropFirst())
            }
        } else if trimmed.hasPrefix(">") {
            let leadingCount = line.prefix { $0 == " " || $0 == "\t" }.count
            let nbspPrefix = String(repeating: "\u{00A0}", count: min(leadingCount, 8))
            if trimmed.hasPrefix("> ") {
                let rest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                return "\(nbspPrefix)› \(rest)"
            }
            return "\(nbspPrefix)›\(trimmed.dropFirst())"
        }

        // 2. Top-level Claude Code / Antigravity `⏺` or `●` markers
        if !line.hasPrefix(" ") && !line.hasPrefix("\t"),
           line.hasPrefix("⏺") || line.hasPrefix("●") {
            let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return "" }
            if FeishuTerminalOutputSegmenter.isToolHeaderBody(rest) {
                return "▸ \(inlineCodeSpan(rest))"
            }
            return "• \(rest)"
        }

        // 3. Tool result tree sub-lines (`  ⎿  Read 120 lines`, `  └ Found 3 matches`) -> muted `↳ ...`
        if (trimmed.hasPrefix("⎿") || trimmed.hasPrefix("└") || trimmed.hasPrefix("├")),
           let match = treeSublineRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let swiftRange = Range(match.range, in: trimmed) {
            let sub = String(trimmed[swiftRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return sub.isEmpty ? "" : "<font color='grey'>↳ \(escapeMarkdownInline(sub))</font>"
        }

        // 4. Boxed / left-bordered TUI callout lines (`│ ... │`, `┃ ...`)
        if let first = trimmed.first, first == "│" || first == "┃" {
            let inner = stripOuterVerticalBoxBars(trimmed)
            guard !inner.isEmpty else { return "" }
            let safeInner = inner.hasPrefix(">") ? ("›" + String(inner.dropFirst())) : inner
            return "<font color='grey'>▎</font> \(safeInner)"
        }

        // 5. Track A thinking-summary progress lines (`  💭 <summary>`) -> subtle grey prose
        if (line.hasPrefix("  ") || line.hasPrefix("\t")), trimmed.hasPrefix("💭 ") {
            let summary = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard !summary.isEmpty else { return "" }
            return "<font color='grey'>💭 \(escapeMarkdownInline(summary))</font>"
        }

        // 6. Turn duration / completion stamps
        if matchesRegex(trimmed, workedDurationRegex) {
            return "<font color='grey'>\(escapeMarkdownInline(trimmed))</font>"
        }

        // 7. Indentation handling
        var spaceEquivalent = 0
        var contentStart = line.startIndex
        while contentStart < line.endIndex {
            let ch = line[contentStart]
            if ch == " " {
                spaceEquivalent += 1
                contentStart = line.index(after: contentStart)
            } else if ch == "\t" {
                spaceEquivalent += 4
                contentStart = line.index(after: contentStart)
            } else {
                break
            }
        }
        if spaceEquivalent >= 4 {
            let nbsp = String(repeating: "\u{00A0}", count: min(spaceEquivalent, 16))
            return nbsp + String(line[contentStart...])
        }
        if spaceEquivalent > 0 {
            if matchesRegex(trimmed, indentedMenuRegex)
                || trimmed.hasPrefix("- ")
                || trimmed.hasPrefix("* ")
                || trimmed.hasPrefix("+ ") {
                let nbsp = String(repeating: "\u{00A0}", count: spaceEquivalent)
                return nbsp + trimmed
            }
            return trimmed
        }

        return line
    }

    private static let boxCornerChars = CharacterSet(charactersIn: "╭╮╰╯┌┐└┘├┤┬┴┼")
    private static let boxFrameChars = CharacterSet(charactersIn: "─━═┄┈╴╶╭╮╰╯┌┐└┘├┤┬┴┼-")
    private static let cardDividerRuleChars = CharacterSet(charactersIn: "─━═┄┈╴╶-")

    private static func isBoxFrameBorderLine(_ trimmed: String) -> Bool {
        guard trimmed.count >= 6 else { return false }
        guard trimmed.unicodeScalars.contains(where: { boxCornerChars.contains($0) }) else { return false }
        return trimmed.unicodeScalars.allSatisfy { boxFrameChars.contains($0) }
    }

    private static func isCardDividerLine(_ trimmed: String) -> Bool {
        guard trimmed.count >= 12 else { return false }
        return trimmed.unicodeScalars.allSatisfy { cardDividerRuleChars.contains($0) }
    }

    // MARK: - Proactive DLP & Secret Redaction

    // Linear-time email patterns (RFC 1035 bounded labels prevent polynomial/cubic ReDoS backtracking).
    private static let emailAuditRegex: NSRegularExpression = compileStaticRegex(
        #"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]{1,64})@([A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){0,12}\.[A-Za-z]{2,63})(?![A-Za-z0-9-])"#
    )
    private static let maskedEmailAuditRegex: NSRegularExpression = compileStaticRegex(
        #"\*\*\*@([A-Za-z0-9-]{1,63}(?:\.[A-Za-z0-9-]{1,63}){0,12}\.[A-Za-z]{2,63})(?![A-Za-z0-9-])"#
    )
    private static let phoneAuditRegex: NSRegularExpression = compileStaticRegex(
        #"(?<![0-9])(1[3-9][0-9])[0-9]{4}([0-9]{4})(?![0-9])"#
    )
    // Bounded PEM private key scan (max 16 KiB body, stops before nested BEGIN) prevents quadratic backtracking.
    private static let privateKeyBlockRegex: NSRegularExpression = compileStaticRegex(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?:(?:(?!-----BEGIN )[\s\S]){0,16384}?-----END [A-Z0-9 ]*PRIVATE KEY-----|[^\n]{0,16384})"#
    )
    private static let secretTokenRegex: NSRegularExpression = compileStaticRegex(
        #"\b(?:sk-(?:proj-|ant-api\d+-|live-|test-)?[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,}|xox[baprs]-[A-Za-z0-9-]{16,}|(?:AKIA|ASIA|AIDA|AROA)[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35})\b"#
    )
    private static let bearerTokenRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)\b(Bearer\s+)([A-Za-z0-9._~+/=-]{16,})"#
    )
    // A JSON Web Token: header and payload are base64url JSON objects, so both start with `eyJ`.
    private static let jwtRegex: NSRegularExpression = compileStaticRegex(
        #"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,4096}\.eyJ[A-Za-z0-9_-]{8,8192}(?:\.[A-Za-z0-9_-]{0,4096}){0,3}"#
    )
    private static let privateKeyBeginRegex: NSRegularExpression = compileStaticRegex(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    private static let privateKeyEndRegex: NSRegularExpression = compileStaticRegex(
        #"-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    // One line of a PEM body as a terminal shows it: a single base64 run (group 1), after an
    // optional line number or diff marker.
    private static let privateKeyBodyLineRegex: NSRegularExpression = compileStaticRegex(
        #"^[ \t]*(?:[0-9]{1,6}[ \t→│|:]{1,3})?[+\->|]?[ \t]*([A-Za-z0-9+/=]{1,512})[ \t\r]*$"#
    )
    private static let privateKeyHeaderLineRegex: NSRegularExpression = compileStaticRegex(
        #"^[ \t]*(?:Proc-Type|DEK-Info):[^\n]{0,128}$"#
    )
    // `NAME=value` or `name: value` where the name ends in a word that says the value is a secret.
    // 1: the name with its separator and opening quote, 2: the name, 3: the separator,
    // 4/5: a quoted value, 6: a bare value. A name right after `?`, `&`, `#`, `;` or `/` is a URL
    // parameter and is left alone: Fugue's own links carry `token=`.
    private static let secretAssignmentRegex: NSRegularExpression = compileStaticRegex(
        #"(?i)(?<![A-Za-z0-9_.?&#;/-])(["']?([A-Za-z0-9_.-]{0,48}(?:pass(?:word|wd|phrase)|secret|token|(?:api|access|secret|private|auth|encryption|signing)[_-]?key))["']?([ \t]{0,3}(?::=|[:=])[ \t]{0,3})(?![=:>]))(?:"([^"\n]{1,512})"|'([^'\n]{1,512})'|([^\s"'`,;&|<>(){}\[\]]{1,512}))"#
    )
    // The words a name must end in for `secretAssignmentRegex` to match it, lower case.
    private static let secretNameEndings: [[UInt8]] = ["password", "passwd", "passphrase", "secret", "token", "key"]
        .map { Array($0.utf8) }
    // What code puts where a secret would be: a type, not a value (`Uint8Array`, `Ed25519PrivateKey`).
    private static let typeNameShapeRegex: NSRegularExpression = compileStaticRegex(
        #"^[A-Za-z]+[0-9]{1,5}[A-Za-z]*$"#
    )

    private static let secretTokenMarkers: [String] = [
        "sk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
        "xox", "AKIA", "ASIA", "AIDA", "AROA", "AIza"
    ]

    /// Fast pre-check covering everything `redactSecrets` can match: the prefixes of
    /// `privateKeyBlockRegex`, `secretTokenRegex`, `bearerTokenRegex` and `jwtRegex`, and a secret
    /// name before `:` or `=`. Returns `false` for clean card JSON so `redactSecretsInJSON`
    /// avoids full JSON decode/traversal/re-encode on every streaming patch.
    static func mayContainSecretMarker(
        _ text: String,
        allowJSONUnicodeEscapeFallback: Bool = false
    ) -> Bool {
        guard !text.isEmpty else { return false }
        if text.contains("PRIVATE KEY") { return true }
        for marker in secretTokenMarkers {
            if text.contains(marker) { return true }
        }
        if text.range(of: "bearer", options: .caseInsensitive) != nil {
            return true
        }
        if text.contains("eyJ") || mayContainSecretAssignment(text) {
            return true
        }
        // In raw JSON mode, conservatively fall through if `\u` escapes appear (e.g. `\u0073k-`).
        if allowJSONUnicodeEscapeFallback && text.contains("\\u") {
            return true
        }
        return false
    }

    /// Whether a `:` or `=` in `text` follows a word that names a secret, the only place
    /// `secretAssignmentRegex` can match, in plain text or raw JSON (`\"password\":`). A byte
    /// search, not a pattern: this runs on every outbound text, most of which has no such word.
    private static func mayContainSecretAssignment(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            for separator in [Int32(0x3A), Int32(0x3D)] {
                var searched = 0
                while searched < bytes.count, let hit = memchr(base + searched, separator, bytes.count - searched) {
                    let index = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    if secretNameEnds(in: bytes, before: index) { return true }
                    searched = index + 1
                }
            }
            return false
        }
    }

    /// Whether the text before `index`, less the blanks, quotes and backslash that can stand
    /// between a name and its separator, ends in one of `secretNameEndings`.
    private static func secretNameEnds(in bytes: UnsafeBufferPointer<UInt8>, before index: Int) -> Bool {
        var end = index
        skipping: while end > 0, index - end < 6 {
            switch bytes[end - 1] {
            case 0x20, 0x09, 0x22, 0x27, 0x5C: end -= 1
            default: break skipping
            }
        }
        for ending in secretNameEndings where ending.count <= end {
            var matched = true
            for offset in ending.indices where bytes[end - ending.count + offset] | 0x20 != ending[offset] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    /// JSON-aware secret redaction: decodes valid JSON, redacts every `String` leaf value without
    /// ever corrupting JSON syntax/escapes (e.g. escaped quotes or PEM headers across separate fields),
    /// and re-encodes only when at least one leaf actually changed. Falls back to plain redaction for non-JSON.
    static func redactSecretsInJSON(_ rawJSON: String) -> String {
        guard mayContainSecretMarker(rawJSON, allowJSONUnicodeEscapeFallback: true) else {
            return rawJSON
        }
        return redactJSONStringLeaves(rawJSON, transform: redactSecrets)
    }

    /// JSON-aware DLP audit redaction (used for enterprise `230028` retry on JSON `content` payloads).
    static func redactSensitiveAuditPatternsInJSON(_ rawJSON: String, aggressive: Bool = false) -> String {
        redactJSONStringLeaves(rawJSON) { redactSensitiveAuditPatterns($0, aggressive: aggressive) }
    }

    private static func redactJSONStringLeaves(_ rawJSON: String, transform: (String) -> String) -> String {
        guard !rawJSON.isEmpty else { return rawJSON }
        guard let data = rawJSON.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return transform(rawJSON)
        }
        var didChange = false
        let redacted = recursivelyRedactJSONValue(parsed, transform: transform, didChange: &didChange)
        guard didChange else { return rawJSON }
        guard JSONSerialization.isValidJSONObject(redacted),
              let reencoded = try? JSONSerialization.data(withJSONObject: redacted, options: [.withoutEscapingSlashes]),
              let output = String(data: reencoded, encoding: .utf8) else {
            return transform(rawJSON)
        }
        return output
    }

    private static func recursivelyRedactJSONValue(
        _ value: Any,
        transform: (String) -> String,
        didChange: inout Bool
    ) -> Any {
        if let str = value as? String {
            let updated = transform(str)
            if updated != str {
                didChange = true
            }
            return updated
        }
        if let dict = value as? [String: Any] {
            var copy: [String: Any]?
            for (key, elem) in dict {
                var childChanged = false
                let updated = recursivelyRedactJSONValue(elem, transform: transform, didChange: &childChanged)
                if childChanged {
                    if copy == nil {
                        copy = dict
                    }
                    copy?[key] = updated
                    didChange = true
                }
            }
            return copy ?? value
        }
        if let array = value as? [Any] {
            var copy: [Any]?
            for idx in array.indices {
                var childChanged = false
                let updated = recursivelyRedactJSONValue(array[idx], transform: transform, didChange: &childChanged)
                if childChanged {
                    if copy == nil {
                        copy = array
                    }
                    copy?[idx] = updated
                    didChange = true
                }
            }
            return copy ?? value
        }
        return value
    }

    /// Proactively masks high-confidence API keys, cloud credentials, Bearer tokens, JSON Web Tokens,
    /// values assigned to secret names and PEM private keys (whole, or cut off at either end)
    /// BEFORE outbound card/message transmission, without disturbing normal code, URLs, or Feishu IDs.
    static func redactSecrets(_ text: String) -> String {
        guard mayContainSecretMarker(text) else { return text }
        var current = text
        if current.contains("PRIVATE KEY") {
            current = redactPartialPrivateKeys(current)
            let ns = current as NSString
            current = privateKeyBlockRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_PRIVATE_KEY]"
            )
        }
        if secretTokenMarkers.contains(where: { current.contains($0) }) {
            let ns = current as NSString
            current = secretTokenRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_SECRET]"
            )
        }
        if current.range(of: "bearer", options: .caseInsensitive) != nil {
            let ns = current as NSString
            current = bearerTokenRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1[REDACTED_SECRET]"
            )
        }
        if current.contains("eyJ") {
            let ns = current as NSString
            current = jwtRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "[REDACTED_SECRET]"
            )
        }
        if mayContainSecretAssignment(current) {
            current = redactSecretAssignments(current)
        }
        return current
    }

    /// Removes the body of a private key whose `BEGIN` or `END` line is missing from `text`: a
    /// terminal UI folds long output ("… +23 lines") and a card shows only the end of a long
    /// segment, so half a key is common. The marker line itself is replaced by the caller's block
    /// pattern (`BEGIN`) or here (`END`). Only lines that are a single base64 run next to the
    /// marker go, so the text around the key stays.
    private static func redactPartialPrivateKeys(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func range(of regex: NSRegularExpression, in line: String) -> NSRange? {
            guard line.contains("PRIVATE KEY-----") else { return nil }
            let found = regex.rangeOfFirstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            return found.location == NSNotFound ? nil : found
        }
        func matches(_ regex: NSRegularExpression, _ line: String) -> NSTextCheckingResult? {
            regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
        }
        /// The base64 text of a key body line, "" for a PEM header line, nil for anything else.
        func bodyText(_ line: String) -> String? {
            if let match = matches(privateKeyBodyLineRegex, line) {
                return (line as NSString).substring(with: match.range(at: 1))
            }
            return matches(privateKeyHeaderLineRegex, line) == nil ? nil : ""
        }
        /// A short word at the far end of a run is as likely the next line of output as key text.
        func isDoubtful(_ body: String) -> Bool {
            !body.isEmpty && body.count < 16 && body.allSatisfy(\.isLetter)
        }

        // A `BEGIN` with no `END` before the next `BEGIN` or the end of the text, and an `END`
        // with no `BEGIN` before it, are each half of a key.
        var unterminatedBegins: [Int] = []
        var orphanEnds: [Int] = []
        var openBegin: Int?
        for (index, line) in lines.enumerated() {
            let begin = range(of: privateKeyBeginRegex, in: line)
            let end = range(of: privateKeyEndRegex, in: line)
            if let end, begin == nil || end.location < begin!.location {
                if openBegin == nil { orphanEnds.append(index) }
                openBegin = nil
            }
            if let begin {
                if let openBegin { unterminatedBegins.append(openBegin) }
                openBegin = (end.map { $0.location > begin.location } ?? false) ? nil : index
            }
        }
        if let openBegin { unterminatedBegins.append(openBegin) }
        guard !unterminatedBegins.isEmpty || !orphanEnds.isEmpty else { return text }

        var removed = Set<Int>()
        for index in unterminatedBegins {
            // Text after the marker on its own line means the marker is quoted in code or prose.
            guard let begin = range(of: privateKeyBeginRegex, in: lines[index]),
                  (lines[index] as NSString).substring(from: NSMaxRange(begin))
                      .trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            var run: [(index: Int, body: String)] = []
            var next = index + 1
            while next < lines.count, run.count < 4096 {
                if let body = bodyText(lines[next]) {
                    run.append((next, body))
                } else if run.last?.body == "", lines[next].trimmingCharacters(in: .whitespaces).isEmpty {
                    run.append((next, ""))
                } else {
                    break
                }
                next += 1
            }
            while run.count > 1, let last = run.last, isDoubtful(last.body) { run.removeLast() }
            removed.formUnion(run.map(\.index))
        }
        for index in orphanEnds {
            var run: [(index: Int, body: String)] = []
            var previous = index - 1
            while previous >= 0, run.count < 4096, !removed.contains(previous), let body = bodyText(lines[previous]) {
                run.append((previous, body))
                previous -= 1
            }
            while run.count > 1, let first = run.last, isDoubtful(first.body) { run.removeLast() }
            removed.formUnion(run.map(\.index))
            if let end = range(of: privateKeyEndRegex, in: lines[index]) {
                lines[index] = (lines[index] as NSString).replacingCharacters(in: end, with: "[REDACTED_PRIVATE_KEY]")
            }
        }
        return lines.enumerated().filter { !removed.contains($0.offset) }.map(\.element).joined(separator: "\n")
    }

    /// Masks the value in `NAME=value` and `name: value` where the name says the value is a secret.
    /// To leave prose and code alone, a value only counts when it looks like one: anything set on
    /// an upper-case environment name (`DB_PASSWORD=postgres`), otherwise a single word mixing
    /// letters and digits (`password: "hunter2"`, `aws_secret_access_key = wJalr…`), and for a
    /// name that only says `token` a long one. Types, numbers, variables and paths are not values,
    /// which also lets an unquoted word with one number in it through (`password: hunter2`).
    private static func redactSecretAssignments(_ text: String) -> String {
        let ns = text as NSString
        let matches = secretAssignmentRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        // Built front to back: replacing in place would move the rest of the text for every match.
        var output = ""
        var copied = 0
        for match in matches where match.numberOfRanges >= 7 {
            let quotedRange = match.range(at: 4).location != NSNotFound ? match.range(at: 4) : match.range(at: 5)
            let isQuoted = quotedRange.location != NSNotFound
            let valueRange = isQuoted ? quotedRange : match.range(at: 6)
            guard valueRange.location != NSNotFound else { continue }
            let name = ns.substring(with: match.range(at: 2))
            let value = ns.substring(with: valueRange)
            let isEnvironmentName = ns.substring(with: match.range(at: 3)) == "="
                && name == name.uppercased()
                && name.contains(where: \.isLetter)
            guard isSecretValue(value, name: name, isQuoted: isQuoted, isEnvironmentName: isEnvironmentName) else {
                continue
            }
            output += ns.substring(with: NSRange(location: copied, length: valueRange.location - copied))
            output += "[REDACTED_SECRET]"
            copied = NSMaxRange(valueRange)
        }
        guard copied > 0 else { return text }
        return output + ns.substring(from: copied)
    }

    private static let nonSecretValueWords: Set<String> = [
        "true", "false", "null", "none", "nil", "undefined", "yes", "no", "on", "off"
    ]

    private static func isSecretValue(_ value: String, name: String, isQuoted: Bool, isEnvironmentName: Bool) -> Bool {
        guard !value.contains("REDACTED"),
              !value.hasPrefix("$"), !value.hasPrefix("%"), !value.hasPrefix("*"),
              Double(value) == nil,
              !nonSecretValueWords.contains(value.lowercased()),
              Set(value).count > 1 else { return false }
        if isEnvironmentName { return value.count >= 3 }
        // Outside the environment, `token` alone also names the tokens of a parser or a model.
        let minimumLength = name.lowercased().hasSuffix("token") ? 16 : (isQuoted ? 6 : 8)
        guard value.count >= minimumLength,
              !value.contains(where: \.isWhitespace),
              value.contains(where: \.isLetter), value.contains(where: \.isNumber) else { return false }
        if isQuoted { return true }
        if value.hasPrefix("/") || value.hasPrefix("./") || value.hasPrefix("~") || value.contains("://") { return false }
        let ns = value as NSString
        return typeNameShapeRegex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) == nil
    }

    /// Masks email addresses and high-confidence secrets proactively on every outbound card/message
    /// so sensitive credentials never leave Fugue in plaintext and enterprise Feishu DLP audit
    /// (`ErrCode 230028: EMAIL_ADDRESS`) does not reject startup banners or `git log` output.
    /// When `aggressive == true` (on `230028` retry), also inserts a zero-width break after `@` and masks phone numbers.
    static func redactSensitiveAuditPatterns(_ text: String, aggressive: Bool = false) -> String {
        guard !text.isEmpty else { return text }
        var current = redactSecrets(text)
        let atSeparator = aggressive ? "@\u{200B}" : "@"
        if current.contains("@") {
            let ns = current as NSString
            let matches = emailAuditRegex.matches(in: current, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let mutable = NSMutableString(string: current)
                for match in matches.reversed() where match.numberOfRanges >= 3 {
                    let local = ns.substring(with: match.range(at: 1))
                    let domain = ns.substring(with: match.range(at: 2))
                    let visiblePrefix = String(local.prefix(min(2, local.count)))
                    let masked = "\(visiblePrefix)***\(atSeparator)\(domain)"
                    mutable.replaceCharacters(in: match.range, with: masked)
                }
                current = mutable as String
            }
        }
        if aggressive {
            if current.contains("***@") {
                let ns = current as NSString
                current = maskedEmailAuditRegex.stringByReplacingMatches(
                    in: current,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: "***@\u{200B}$1"
                )
            }
            let ns = current as NSString
            current = phoneAuditRegex.stringByReplacingMatches(
                in: current,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1****$2"
            )
        }
        return current
    }

    /// Field-level DLP redaction over pre-classified visible items (eliminates re-classifying after redaction).
    /// Joins block lines before running `redactSensitiveAuditPatterns` so multi-line secrets (e.g. PEM private keys)
    /// are redacted cleanly across line boundaries without leaking intermediate body lines.
    static func redactVisibleItems(_ items: [FeishuClassifiedCoalescedItem]) -> [FeishuClassifiedCoalescedItem] {
        func redactBlock(_ input: FeishuClassifiedBlock) -> FeishuClassifiedBlock {
            var block = input
            if !block.lines.isEmpty {
                let joined = block.lines.joined(separator: "\n")
                let redacted = redactSensitiveAuditPatterns(joined)
                block.lines = redacted.components(separatedBy: "\n")
            }
            if var tool = block.toolSummary {
                tool.detail = redactSensitiveAuditPatterns(tool.detail)
                tool.sourceLine = redactSensitiveAuditPatterns(tool.sourceLine)
                block.toolSummary = tool
            }
            return block
        }

        return items.map { item in
            switch item {
            case .block(let block):
                return .block(redactBlock(block))
            case .toolBatch(let tools, let blocks, let foldedTitle):
                let redactedTools = tools.map { tool in
                    FeishuClassifiedToolSummary(
                        name: tool.name,
                        detail: redactSensitiveAuditPatterns(tool.detail),
                        sourceLine: redactSensitiveAuditPatterns(tool.sourceLine)
                    )
                }
                return .toolBatch(
                    tools: redactedTools,
                    blocks: blocks.map(redactBlock),
                    foldedTitle: redactSensitiveAuditPatterns(foldedTitle)
                )
            }
        }
    }

    /// Dynamically chooses a backtick fence strictly longer than any backtick run in `terminalText`
    /// so raw terminal output containing ``` cannot break out of the Card 2.0 code block.
    static func wrapTerminalCodeBlock(_ terminalText: String, language: String = "text") -> String {
        var maxRun = 0
        var currentRun = 0
        for ch in terminalText {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: max(3, maxRun + 1))
        return "\(fence)\(language)\n\(terminalText)\n\(fence)"
    }

    /// Closes an unbalanced Markdown code fence if prefix/suffix clipping split inside a code block.
    static func closeUnbalancedCodeFence(_ markdown: String) -> String {
        var fenceCount = 0
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                fenceCount += 1
            }
        }
        if fenceCount % 2 != 0 {
            return markdown + "\n```"
        }
        return markdown
    }

    static func escapeMarkdownInline(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
    }
}
