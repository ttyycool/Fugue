import Foundation

/// High-level semantic category for every line/block emitted by a coding agent CLI
/// in the terminal or structured session transcript.
public enum AgentOutputCategory: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case startupBanner
    case userPrompt
    case thinking
    case timingMeta
    case toolCall
    case narrative
    case interactivePrompt
    case chromeNoise

    public var displayLabel: String {
        switch self {
        case .startupBanner: return "启动横幅 (startupBanner)"
        case .userPrompt: return "用户输入 (userPrompt)"
        case .thinking: return "思考过程 (thinking)"
        case .timingMeta: return "耗时与快捷提示 (timingMeta)"
        case .toolCall: return "工具调用 (toolCall)"
        case .narrative: return "正式回复 (narrative)"
        case .interactivePrompt: return "交互确认 (interactivePrompt)"
        case .chromeNoise: return "界面噪音 (chromeNoise)"
        }
    }
}

public typealias FeishuOutputCategory = AgentOutputCategory

public struct AgentClassifiedToolSummary: Equatable, Codable, Sendable {
    public var name: String
    public var detail: String
    public var sourceLine: String

    public init(name: String, detail: String, sourceLine: String) {
        self.name = name
        self.detail = detail
        self.sourceLine = sourceLine
    }
}

public typealias FeishuClassifiedToolSummary = AgentClassifiedToolSummary

public struct AgentClassifiedBlock: Equatable, Sendable {
    public var category: AgentOutputCategory
    public var lines: [String]
    public var lineRange: Range<Int>
    public var toolSummary: AgentClassifiedToolSummary?

    public init(
        category: AgentOutputCategory,
        lines: [String],
        lineRange: Range<Int>,
        toolSummary: AgentClassifiedToolSummary? = nil
    ) {
        self.category = category
        self.lines = lines
        self.lineRange = lineRange
        self.toolSummary = toolSummary
    }

    public var text: String {
        lines.joined(separator: "\n")
    }

    public var characterCount: Int {
        guard !lines.isEmpty else { return 0 }
        return lines.reduce(lines.count - 1) { $0 + $1.count }
    }
}

public typealias FeishuClassifiedBlock = AgentClassifiedBlock

public enum AgentClassifiedCoalescedItem: Equatable, Sendable {
    case block(AgentClassifiedBlock)
    case toolBatch(tools: [AgentClassifiedToolSummary], blocks: [AgentClassifiedBlock], foldedTitle: String)

    public var blockCount: Int {
        switch self {
        case .block: return 1
        case .toolBatch(_, let blocks, _): return blocks.count
        }
    }

    public var characterCount: Int {
        switch self {
        case .block(let block): return block.characterCount
        case .toolBatch(_, let blocks, _):
            return blocks.reduce(0) { $0 + $1.characterCount }
        }
    }
}

public typealias FeishuClassifiedCoalescedItem = AgentClassifiedCoalescedItem

public struct AgentCategoryMetrics: Equatable, Codable, Sendable {
    public var blockCount: Int = 0
    public var lineCount: Int = 0
    public var characterCount: Int = 0

    public init(blockCount: Int = 0, lineCount: Int = 0, characterCount: Int = 0) {
        self.blockCount = blockCount
        self.lineCount = lineCount
        self.characterCount = characterCount
    }
}

public typealias FeishuCategoryMetrics = AgentCategoryMetrics

public struct AgentClassificationResult: Equatable, Sendable {
    public var blocks: [AgentClassifiedBlock]

    public init(blocks: [AgentClassifiedBlock]) {
        self.blocks = blocks
    }

    public var coalescedItems: [AgentClassifiedCoalescedItem] {
        FeishuOutputClassifier.coalesce(blocks: blocks, hiding: [])
    }

    public var metricsByCategory: [AgentOutputCategory: AgentCategoryMetrics] {
        FeishuOutputClassifier.computeMetricsByCategory(from: blocks)
    }

    public var toolBatchCount: Int {
        coalescedItems.reduce(0) { count, item in
            if case .toolBatch = item { return count + 1 }
            return count
        }
    }

    /// Re-coalesces classified blocks while hiding the chosen categories so consecutive tool calls
    /// separated only by hidden thinking/timing/chrome noise merge into a single `toolBatch`.
    public func coalescedItems(hiding hiddenCategories: Set<AgentOutputCategory>) -> [AgentClassifiedCoalescedItem] {
        FeishuOutputClassifier.coalesce(blocks: blocks, hiding: hiddenCategories)
    }
}

public typealias FeishuClassificationResult = AgentClassificationResult

/// A card-sized slice paired with its already-classified visible items so Feishu card building
/// and sync predicates run in a single pass without re-classifying each card's text.
public struct FeishuClassifiedSegment: Equatable, Sendable {
    public var slice: FeishuTerminalOutputSegmenter.SegmentSlice
    public var visibleItems: [FeishuClassifiedCoalescedItem]

    public init(
        slice: FeishuTerminalOutputSegmenter.SegmentSlice,
        visibleItems: [FeishuClassifiedCoalescedItem]
    ) {
        self.slice = slice
        self.visibleItems = visibleItems
    }

    public var text: String { slice.text }
    public var startLine: Int { slice.startLine }
    public var endLine: Int { slice.endLine }

    public var startsWithUserPrompt: Bool {
        if case .block(let first) = visibleItems.first, first.category == .userPrompt {
            return true
        }
        return false
    }

    public var isStartupBannerOnly: Bool {
        guard !visibleItems.isEmpty else { return false }
        return visibleItems.allSatisfy { item in
            if case .block(let block) = item, block.category == .startupBanner {
                return true
            }
            return false
        }
    }

    public var isPromptOnly: Bool {
        guard !visibleItems.isEmpty else { return false }
        var sawPrompt = false
        for item in visibleItems {
            guard case .block(let block) = item else { return false }
            switch block.category {
            case .userPrompt:
                sawPrompt = true
            case .startupBanner:
                continue
            default:
                return false
            }
        }
        return sawPrompt
    }
}

/// Pure, side-effect-free classifier that tags coding-agent terminal captures into semantic
/// categories so presentation rules (hide thinking, fold consecutive tool calls, keep prompts/answers)
/// can be configured independently from parsing.
public struct FeishuOutputDisplayOptions: Equatable, Hashable, Sendable {
    public var showToolCalls: Bool
    public var showThinkingProcess: Bool

    public init(showToolCalls: Bool = true, showThinkingProcess: Bool = false) {
        self.showToolCalls = showToolCalls
        self.showThinkingProcess = showThinkingProcess
    }

    public static let `default` = FeishuOutputDisplayOptions()

    public var hiddenCategories: Set<FeishuOutputCategory> {
        var hidden: Set<FeishuOutputCategory> = [.timingMeta, .chromeNoise]
        if !showToolCalls {
            hidden.insert(.toolCall)
        }
        if !showThinkingProcess {
            hidden.insert(.thinking)
        }
        return hidden
    }
}

public enum FeishuOutputClassifier: Sendable {
    public static let defaultFeishuHiddenCategories: Set<FeishuOutputCategory> = [
        .thinking,
        .timingMeta,
        .chromeNoise
    ]

    private static let invisibleClassifierScalars = CharacterSet(
        charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{2060}\u{FE0E}\u{FE0F}"
    )
    private static let leadingUIGlyphScalars = CharacterSet(
        charactersIn: "∴✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏·•●⏺▸▾▶▼▷▽►◄✦✧❖◇◆▪▫◦○◎◉✓✔✗✘⚙🔧⟳↻⏳⌛⚡💭💡🧠⏱❯›→"
    )
    private static let leadingTreeOrUIGlyphScalars = leadingUIGlyphScalars.union(CharacterSet(charactersIn: "└├⎿─"))
    private static let actionToolGlyphScalars = CharacterSet(
        charactersIn: "✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏▸▾▶▼▷▽►◄✦✧❖◇◆▪▫◦○◎◉✓✔✗✘⚙🔧⟳↻⏳⌛⚡→"
    )
    private static let thinkingLineRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:thought\s+(?:for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h|hr|hrs|min|mins|sec|secs)\s*)+|\(\s*(?:<\s*)?\d+(?:\.\d+)?\s*(?:ms|s|m|h)[^)]*\))|reasoned\s+for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h)\s*)+|(?:thinking(?:\s+process)?|reasoning|compacting)(?:\.{3}|…|:|\s*\(|\s|$)|working(?:\.{3}|…|\s+on\b|\s+for\b))"#,
        options: [.caseInsensitive]
    )
    private static let timingMetaRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:worked|cooked|baked|churned|brewed|crunched|sautéed)\s+for\s+(?:<\s*)?\d+|^(?:\(?\s*ctrl\+[a-z]\s+to\s+(?:expand|collapse|review|send|stop|cancel|interrupt)[^)]*\)?)$"#,
        options: [.caseInsensitive]
    )
    private static let spinnerCharSet = CharacterSet(charactersIn: "✢✳✶✻✽◐◓◑◒⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
    private static let agyStrictPastToolRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:Ran|Explored|Applying\s+patch|Edited|Wrote|Listed|Searched|Called|Deleted|Browsed|Spawned|Executed)\b"#
    )
    private static let agyPastOrPresentToolRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:Ran|Running|Read|Reading|View|Viewed|Viewing|List|Listed|Listing|Edit|Edited|Editing|Write|Wrote|Writing|Update|Updated|Updating|Create|Created|Creating|Delete|Deleted|Deleting|Search|Searched|Searching|Explore|Explored|Exploring|Execute|Executed|Executing|Call|Called|Calling|Check|Checked|Checking|Browse|Browsed|Browsing|Message|Messaged|Messaging|Spawn|Spawned|Spawning|Applying\s+patch|Explored\s+\d+)\b"#
    )
    private static let iconBareToolVerbRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:read(?:ing)?|view(?:ed|ing)?|edit(?:ed|ing)?|writ(?:e|ing)|wrote|search(?:ed|ing)?|grep(?:ping)?|glob(?:bing)?|find(?:ing)?|list(?:ed|ing)?|ls|applying\s+patch)(?:\.{3}|…|:|\s|\(|$)"#,
        options: [.caseInsensitive]
    )
    private static let transientStatusChromeRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:running\s+(?:shell\s+)?commands?|sending\s+message)(?:\s*\([^)]*\)|\s*\d+(?:\.\d+)?\s*(?:ms|s|m))?(?:\.{2,3}|…|:|\s)*$"#,
        options: [.caseInsensitive]
    )
    private static let transientTreeTipRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:⎿|└─*|├─*)\s*tip:\s+"#,
        options: [.caseInsensitive]
    )
    private static let transientKnownTipRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:tip:\s+)?start\s+your\s+message\s+with\s+!\s+to\s+run\s+a\s+shell\s+command\.?$"#,
        options: [.caseInsensitive]
    )
    private static let bareToolArtifactHintRegex: NSRegularExpression = compileStaticRegex(
        #"`[^`]+`|"[^"]+"|'[^']+'|[A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-/]+|\b[A-Za-z0-9_\-]+\.[A-Za-z0-9]{1,8}\b|\b\d+\s+(?:file|files|line|lines|match|matches|search|searches|test|tests|command|commands)\b"#
    )
    private static let menuChoiceLineRegex: NSRegularExpression = compileStaticRegex(
        #"^\s*(?:[❯>▶*\-]\s*)?[1-9][0-9]*[\.\)]\s+.+$"#
    )

    // MARK: - Terminal Screen Classification

    public static func classifyTerminalOutput(
        _ rawCapture: String,
        viewportSnapshot: TerminalViewportCursorSnapshot? = nil
    ) -> FeishuClassificationResult {
        let preprocessed = FeishuTerminalOutputSegmenter.preprocessNormalizedLines(from: rawCapture)
        return classifyNormalizedLines(preprocessed.cleaned, viewportSnapshot: viewportSnapshot)
    }

    public static func classifyNormalizedLines(
        _ normalizedLines: [String],
        viewportSnapshot: TerminalViewportCursorSnapshot? = nil
    ) -> FeishuClassificationResult {
        guard !normalizedLines.isEmpty else {
            return FeishuClassificationResult(blocks: [])
        }

        // Identify exact indices of leading/trailing chrome so nothing is lost —
        // chrome rows are preserved in `blocks` as `.chromeNoise` for auditability.
        let lineCount = normalizedLines.count
        var lineCategories = Array(repeating: FeishuOutputCategory.narrative, count: lineCount)
        var lineTools: [FeishuClassifiedToolSummary?] = Array(repeating: nil, count: lineCount)

        let chromeIndices = detectChromeLineIndices(normalizedLines, viewportSnapshot: viewportSnapshot)
        for idx in chromeIndices {
            lineCategories[idx] = .chromeNoise
        }

        // Mark leading startup banner rows (headline + up to 3 metadata rows).
        var firstContentIdx = 0
        while firstContentIdx < lineCount &&
                (chromeIndices.contains(firstContentIdx) || normalizedLines[firstContentIdx].trimmingCharacters(in: .whitespaces).isEmpty) {
            if normalizedLines[firstContentIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                lineCategories[firstContentIdx] = .chromeNoise
            }
            firstContentIdx += 1
        }
        if firstContentIdx < lineCount && isStartupBannerStart(normalizedLines[firstContentIdx]) {
            lineCategories[firstContentIdx] = .startupBanner
            var bannerCursor = firstContentIdx + 1
            var bannerMetaRows = 0
            while bannerCursor < lineCount && bannerMetaRows < 3 {
                let raw = normalizedLines[bannerCursor]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if chromeIndices.contains(bannerCursor)
                    || trimmed.isEmpty
                    || FeishuTerminalOutputSegmenter.isHorizontalBorderLine(trimmed)
                    || trimmed.hasPrefix("```")
                    || trimmed.hasPrefix("~~~")
                    || isTopLevelPromptLine(in: normalizedLines, at: bannerCursor)
                    || trimmed.hasPrefix("⏺")
                    || trimmed.hasPrefix("●")
                    || trimmed.hasPrefix("• ")
                    || isToolCallLine(raw, trimmed: trimmed)
                    || isThinkingLine(trimmed) {
                    break
                }
                lineCategories[bannerCursor] = .startupBanner
                bannerCursor += 1
                bannerMetaRows += 1
            }
        }

        // Main semantic pass over remaining unclassified lines.
        var inCodeFence = false
        var activeBlockCategory: FeishuOutputCategory?

        for idx in 0..<lineCount {
            if chromeIndices.contains(idx) || lineCategories[idx] == .startupBanner {
                activeBlockCategory = nil
                continue
            }

            let line = normalizedLines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                if inCodeFence {
                    let fenceCategory: FeishuOutputCategory = (activeBlockCategory == .toolCall) ? .toolCall : .narrative
                    lineCategories[idx] = fenceCategory
                } else {
                    lineCategories[idx] = .chromeNoise
                    activeBlockCategory = nil
                }
                continue
            }

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                let fenceCategory: FeishuOutputCategory = (activeBlockCategory == .toolCall) ? .toolCall : .narrative
                lineCategories[idx] = fenceCategory
                activeBlockCategory = fenceCategory
                continue
            }

            if inCodeFence {
                lineCategories[idx] = (activeBlockCategory == .toolCall) ? .toolCall : .narrative
                continue
            }

            if FeishuTerminalOutputSegmenter.isHorizontalBorderLine(trimmed) {
                lineCategories[idx] = .chromeNoise
                activeBlockCategory = nil
                continue
            }

            // Live spinner status row (`⣟  Running command...`, `⢿  <live thinking summary>`): agy and other
            // TUIs repaint it every frame, so it must never reach a card (it leaks thinking and flickers).
            if isBrailleSpinnerStatusLine(trimmed) {
                lineCategories[idx] = .chromeNoise
                activeBlockCategory = nil
                continue
            }

            let isPromptContinuation = activeBlockCategory == .userPrompt && (line.hasPrefix(" ") || line.hasPrefix("\t"))
            if !isPromptContinuation,
               FeishuTerminalOutputSegmenter.isInteractivePromptLine(in: normalizedLines, at: idx)
                || (activeBlockCategory == .interactivePrompt && FeishuTerminalOutputSegmenter.matchesRegex(trimmed, menuChoiceLineRegex)) {
                lineCategories[idx] = .interactivePrompt
                activeBlockCategory = .interactivePrompt
                continue
            }

            if isTopLevelPromptLine(in: normalizedLines, at: idx) {
                lineCategories[idx] = .userPrompt
                activeBlockCategory = .userPrompt
                continue
            }

            if isIndentedThinkingSummaryLine(line, trimmed: trimmed) {
                lineCategories[idx] = .thinking
                activeBlockCategory = .thinking
                continue
            }

            if isTimingMetaLine(trimmed) {
                lineCategories[idx] = .timingMeta
                activeBlockCategory = .timingMeta
                continue
            }

            if isTransientStatusChromeLine(trimmed) || isTransientTipChromeLine(trimmed) {
                lineCategories[idx] = .chromeNoise
                activeBlockCategory = nil
                continue
            }

            if isExplicitThinkingHeader(trimmed) {
                lineCategories[idx] = .thinking
                activeBlockCategory = .thinking
                continue
            }

            if let toolSummary = extractToolSummary(line: line, trimmed: trimmed) {
                lineCategories[idx] = .toolCall
                lineTools[idx] = toolSummary
                activeBlockCategory = .toolCall
                continue
            }

            if isSpinnerThinkingLine(trimmed) {
                lineCategories[idx] = .thinking
                activeBlockCategory = .thinking
                continue
            }

            if isTreeSubline(trimmed) {
                lineCategories[idx] = .toolCall
                activeBlockCategory = .toolCall
                continue
            }

            // Box-framed content (`│ ... │`, `┃ ...`) not already dismissed as promo toast:
            if let boxed = FeishuTerminalOutputSegmenter.extractBoxedCalloutInner(trimmed) {
                if boxed.isEmpty || isTransientStatusChromeLine(boxed) || isTransientTipChromeLine(boxed) {
                    lineCategories[idx] = .chromeNoise
                    activeBlockCategory = nil
                } else if isTimingMetaLine(boxed) {
                    lineCategories[idx] = .timingMeta
                    activeBlockCategory = .timingMeta
                } else if isThinkingLine(boxed) {
                    lineCategories[idx] = .thinking
                    activeBlockCategory = .thinking
                } else if let boxedTool = extractToolSummary(line: boxed, trimmed: boxed) {
                    lineCategories[idx] = .toolCall
                    lineTools[idx] = boxedTool
                    activeBlockCategory = .toolCall
                } else if isInteractivePromptLine(trimmed: boxed) {
                    lineCategories[idx] = .interactivePrompt
                    activeBlockCategory = .interactivePrompt
                } else if activeBlockCategory == .toolCall {
                    lineCategories[idx] = .toolCall
                } else {
                    lineCategories[idx] = .narrative
                    activeBlockCategory = .narrative
                }
                continue
            }

            // Bullet narrative (`⏺ Answer`, `● Answer`, `• Answer`) that wasn't thinking or tool:
            if isRecordBulletNarrative(line: line, trimmed: trimmed) {
                lineCategories[idx] = .narrative
                activeBlockCategory = .narrative
                continue
            }

            // Continuation logic for indented lines under an active block:
            let isIndented = line.hasPrefix(" ") || line.hasPrefix("\t")
            if isIndented {
                switch activeBlockCategory {
                case .thinking:
                    lineCategories[idx] = .thinking
                case .toolCall:
                    lineCategories[idx] = .toolCall
                case .interactivePrompt:
                    lineCategories[idx] = .interactivePrompt
                case .userPrompt:
                    lineCategories[idx] = .userPrompt
                default:
                    lineCategories[idx] = .narrative
                    activeBlockCategory = .narrative
                }
            } else {
                lineCategories[idx] = .narrative
                activeBlockCategory = .narrative
            }
        }

        hideLocalSlashCommands(normalizedLines, categories: &lineCategories, tools: &lineTools)

        // Second pass: if an approval question (`Do you want to ...?` / `Needs approval`) was
        // followed by numbered choices (`1. Yes`, `2. No`), ensure adjacent choices within the
        // same contiguous non-blank cluster share `.interactivePrompt`.
        var blocks: [FeishuClassifiedBlock] = []
        var cursor = 0
        while cursor < lineCount {
            let cat = lineCategories[cursor]
            if cat == .toolCall {
                var end = cursor + 1
                var tool = lineTools[cursor]
                while end < lineCount && lineCategories[end] == .toolCall && lineTools[end] == nil {
                    end += 1
                }
                if tool == nil {
                    tool = FeishuClassifiedToolSummary(
                        name: "tool",
                        detail: FeishuTranscriptExtractor.truncateInline(
                            normalizedLines[cursor].trimmingCharacters(in: .whitespaces),
                            maxLength: 60
                        ),
                        sourceLine: normalizedLines[cursor]
                    )
                }
                blocks.append(FeishuClassifiedBlock(
                    category: .toolCall,
                    lines: Array(normalizedLines[cursor..<end]),
                    lineRange: cursor..<end,
                    toolSummary: tool
                ))
                cursor = end
            } else {
                var end = cursor + 1
                while end < lineCount && lineCategories[end] == cat {
                    end += 1
                }
                blocks.append(FeishuClassifiedBlock(
                    category: cat,
                    lines: Array(normalizedLines[cursor..<end]),
                    lineRange: cursor..<end,
                    toolSummary: nil
                ))
                cursor = end
            }
        }

        return buildResult(from: blocks)
    }

    /// Strips a leading `>`, `❯`, or `›` prompt marker from the first line of a `.userPrompt`
    /// block while retaining its single-line text (`userPrompt保留加粗首行`).
    public static func normalizePromptFirstLine(_ rawFirstLine: String) -> String {
        let trimmed = rawFirstLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("> ") || trimmed.hasPrefix("❯ ") || trimmed.hasPrefix("› ") {
            let rest = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? "›" : "› \(rest)"
        }
        if trimmed == ">" || trimmed == "❯" || trimmed == "›" {
            return "›"
        }
        if trimmed.hasPrefix(">") {
            return "›" + String(trimmed.dropFirst())
        }
        return trimmed
    }

    /// Segments normalized terminal lines into Feishu Card slices according to the user rules:
    /// 1. Hides `.thinking`, `.timingMeta`, and `.chromeNoise`.
    /// 2. Keeps `.startupBanner` and bold-first-line `.userPrompt`.
    /// 3. Keeps one turn on ONE card in chronological order until approaching `maxCharacters`
    ///    of visible text, `maxBytes` of raw text, or `maxPanelsPerCard`, then splits
    ///    deterministically with zero character loss.
    ///
    /// Tool calls render as one collapsed panel per batch, so against `maxCharacters` a batch costs
    /// only `foldedToolPanelWeight` per card, not its full text; its full text still counts toward
    /// `maxBytes`, which keeps the card under Feishu's card size limit.
    public static let foldedToolPanelWeight = 40

    public static func segmentForFeishuCards(
        lines: [String],
        maxCharacters: Int = FeishuTerminalOutputSegmenter.defaultMaxSegmentCharacters,
        maxBytes: Int = FeishuTerminalOutputSegmenter.defaultMaxSegmentBytes,
        maxPanelsPerCard: Int = FeishuTerminalOutputSegmenter.defaultMaxPanelsPerCard,
        displayOptions: FeishuOutputDisplayOptions = .default
    ) -> [FeishuTerminalOutputSegmenter.SegmentSlice] {
        segmentClassifiedForFeishuCards(
            lines: lines,
            maxCharacters: maxCharacters,
            maxBytes: maxBytes,
            maxPanelsPerCard: maxPanelsPerCard,
            displayOptions: displayOptions
        ).map(\.slice)
    }

    /// Single-pass segmentation returning each card slice together with its pre-classified visible
    /// items so card builders and sync heuristics never re-run `classifyNormalizedLines`.
    public static func segmentClassifiedForFeishuCards(
        lines: [String],
        maxCharacters: Int = FeishuTerminalOutputSegmenter.defaultMaxSegmentCharacters,
        maxBytes: Int = FeishuTerminalOutputSegmenter.defaultMaxSegmentBytes,
        maxPanelsPerCard: Int = FeishuTerminalOutputSegmenter.defaultMaxPanelsPerCard,
        displayOptions: FeishuOutputDisplayOptions = .default
    ) -> [FeishuClassifiedSegment] {
        guard !lines.isEmpty else { return [] }
        let effectiveMax = max(200, maxCharacters)
        let effectiveMaxBytes = max(800, maxBytes)
        // Account for Card 2.0 JSON + markdown escaping overhead (~26 KB wire cap leaves room for
        // the card shell and mention footer safely under Feishu's 30 KB hard limit).
        let effectiveMaxWireBytes = max(effectiveMaxBytes, min(26_000, effectiveMaxBytes + 5_000))
        let effectiveMaxPanels = max(2, maxPanelsPerCard)
        let classification = classifyNormalizedLines(lines)
        let visibleItems = classification.coalescedItems(hiding: displayOptions.hiddenCategories)
        guard !visibleItems.isEmpty else { return [] }

        func estimatedLineWireBytes(_ line: String, isTool: Bool) -> Int {
            var bytes = line.utf8.count + 2 // newline `\n` in JSON string
            if isTool {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("⎿") || trimmed.hasPrefix("└") || trimmed.hasPrefix("├") {
                    // Renders as `<font color='grey'>↳ ...</font>`
                    bytes += 44
                } else {
                    // Renders as `▸ `...``
                    bytes += 12
                }
            } else {
                bytes += 4
            }
            return bytes
        }

        func estimatedLinesWireBytes(_ blockLines: [String], isTool: Bool) -> Int {
            blockLines.reduce(0) { $0 + estimatedLineWireBytes($1, isTool: isTool) }
        }

        struct CardDraft {
            var chunks: [(text: String, separator: String)] = []
            var blocks: [FeishuClassifiedBlock] = []
            /// Visible characters; a collapsed tool batch counts as `foldedToolPanelWeight`.
            var charCount: Int = 0
            /// UTF-8 bytes of everything on the card, folded tool text included.
            var byteCount: Int = 0
            /// Estimated Card 2.0 JSON wire bytes (including panel wrappers and tool markup).
            var wireByteCount: Int = 0
            var panelCount: Int = 0
            var hasNonBannerContent: Bool = false
            var lastWasBanner: Bool = false
            var lastWasTool: Bool = false
            var startLine: Int?
            var endLine: Int = 0

            var isEmpty: Bool { chunks.isEmpty }

            mutating func append(
                text: String,
                block: FeishuClassifiedBlock,
                separator: String,
                isBanner: Bool,
                isTool: Bool,
                visibleCharacters: Int? = nil,
                wireBytes: Int? = nil
            ) {
                let effectiveSep = chunks.isEmpty ? "" : separator
                chunks.append((text: text, separator: effectiveSep))
                blocks.append(block)
                charCount += visibleCharacters ?? (effectiveSep.count + text.count)
                let rawDelta = effectiveSep.utf8.count + text.utf8.count
                byteCount += rawDelta
                wireByteCount += wireBytes ?? (rawDelta + (isTool ? 16 : 4))
                if !isBanner {
                    hasNonBannerContent = true
                }
                lastWasBanner = isBanner
                lastWasTool = isTool
                if startLine == nil {
                    startLine = block.lineRange.lowerBound
                }
                if block.lineRange.upperBound > endLine {
                    endLine = block.lineRange.upperBound
                }
            }

            func buildSegment() -> FeishuClassifiedSegment? {
                guard !chunks.isEmpty, let start = startLine else { return nil }
                var joined = ""
                joined.reserveCapacity(charCount)
                for chunk in chunks {
                    joined += chunk.separator
                    joined += chunk.text
                }
                guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let slice = FeishuTerminalOutputSegmenter.SegmentSlice(
                    text: joined,
                    startLine: start,
                    endLine: max(start + 1, endLine)
                )
                let coalesced = FeishuOutputClassifier.coalesce(blocks: blocks, hiding: [])
                return FeishuClassifiedSegment(slice: slice, visibleItems: coalesced)
            }
        }

        var segments: [FeishuClassifiedSegment] = []
        var draft = CardDraft()

        func flushDraft() {
            if let segment = draft.buildSegment() {
                segments.append(segment)
            }
            draft = CardDraft()
        }

        func appendSplitBlockLines(
            _ blockLines: [String],
            baseLine: Int,
            category: FeishuOutputCategory,
            toolSummary: FeishuClassifiedToolSummary?,
            isTool: Bool
        ) {
            guard !blockLines.isEmpty else { return }
            var idx = 0
            while idx < blockLines.count {
                let sep = draft.isEmpty ? "" : (isTool && draft.lastWasTool ? "\n" : "\n\n")
                let remaining = effectiveMax - draft.charCount - sep.count
                let remainingBytes = effectiveMaxBytes - draft.byteCount - sep.utf8.count
                let remainingWireBytes = effectiveMaxWireBytes - draft.wireByteCount - sep.utf8.count
                let firstLineWire = estimatedLineWireBytes(blockLines[idx], isTool: isTool)

                // If remaining room on the active card is tiny (< 240 chars) and the first line
                // cannot even fit, seal the active card first so we start cleanly on a fresh card.
                if !draft.isEmpty
                    && (remaining < 240
                        || blockLines[idx].count > remaining
                        || blockLines[idx].utf8.count > remainingBytes
                        || firstLineWire > remainingWireBytes) {
                    flushDraft()
                    continue
                }

                // Pack as many whole lines as fit within `budget`, falling back to char-level pagination
                // only when a single line itself exceeds `effectiveMax`.
                let budget = draft.isEmpty ? effectiveMax : remaining
                let byteBudget = draft.isEmpty ? effectiveMaxBytes : remainingBytes
                let wireByteBudget = draft.isEmpty ? effectiveMaxWireBytes : remainingWireBytes
                let firstLine = blockLines[idx]
                if (firstLine.count > budget || firstLine.utf8.count > byteBudget) && draft.isEmpty {
                    let lineRange = (baseLine + idx)..<(baseLine + idx + 1)
                    let charPages = FeishuTerminalOutputSegmenter.paginateDeterministically(firstLine, maxCharacters: min(effectiveMax, max(200, effectiveMaxBytes / 3)))
                    for (pageIdx, page) in charPages.enumerated() where !page.isEmpty {
                        if !draft.isEmpty {
                            flushDraft()
                        }
                        if isTool && pageIdx > 0 {
                            draft.panelCount = 1
                        }
                        let pageBlock = FeishuClassifiedBlock(
                            category: category,
                            lines: [page],
                            lineRange: lineRange,
                            toolSummary: isTool ? (toolSummary ?? FeishuClassifiedToolSummary(name: "tool", detail: FeishuTranscriptExtractor.truncateInline(page, maxLength: 60), sourceLine: page)) : nil
                        )
                        draft.append(
                            text: page,
                            block: pageBlock,
                            separator: "",
                            isBanner: false,
                            isTool: isTool,
                            wireBytes: estimatedLineWireBytes(page, isTool: isTool)
                        )
                        if pageIdx < charPages.count - 1 {
                            flushDraft()
                        }
                    }
                    idx += 1
                    continue
                }

                let startIdx = idx
                var accumulated = firstLine
                var accumulatedCount = firstLine.count
                var accumulatedBytes = firstLine.utf8.count
                var accumulatedWireBytes = firstLineWire
                idx += 1
                while idx < blockLines.count {
                    let candidateLen = accumulatedCount + 1 + blockLines[idx].count
                    let candidateBytes = accumulatedBytes + 1 + blockLines[idx].utf8.count
                    let candidateWireBytes = accumulatedWireBytes + estimatedLineWireBytes(blockLines[idx], isTool: isTool)
                    if candidateLen > budget || candidateBytes > byteBudget || candidateWireBytes > wireByteBudget {
                        break
                    }
                    accumulated += "\n"
                    accumulated += blockLines[idx]
                    accumulatedCount = candidateLen
                    accumulatedBytes = candidateBytes
                    accumulatedWireBytes = candidateWireBytes
                    idx += 1
                }
                let range = (baseLine + startIdx)..<(baseLine + idx)
                let sliceLines = Array(blockLines[startIdx..<idx])
                let sliceBlock = FeishuClassifiedBlock(
                    category: category,
                    lines: sliceLines,
                    lineRange: range,
                    toolSummary: isTool ? (toolSummary ?? FeishuClassifiedToolSummary(name: "tool", detail: FeishuTranscriptExtractor.truncateInline(sliceLines.first ?? "", maxLength: 60), sourceLine: sliceLines.first ?? "")) : nil
                )
                draft.append(
                    text: accumulated,
                    block: sliceBlock,
                    separator: sep,
                    isBanner: false,
                    isTool: isTool,
                    wireBytes: accumulatedWireBytes + sep.utf8.count
                )
                if idx < blockLines.count {
                    flushDraft()
                }
            }
        }

        for item in visibleItems {
            switch item {
            case .block(let block):
                switch block.category {
                case .startupBanner:
                    let text = block.lines.joined(separator: "\n")
                    let sep = draft.lastWasBanner ? "\n" : "\n\n"
                    let needed = (draft.isEmpty ? 0 : sep.count) + text.count
                    if !draft.isEmpty && draft.charCount + needed > effectiveMax {
                        flushDraft()
                    }
                    draft.append(text: text, block: block, separator: sep, isBanner: true, isTool: false)

                case .userPrompt:
                    let rawFirst = block.lines.first ?? ""
                    let firstLine = normalizePromptFirstLine(rawFirst)
                    guard !firstLine.isEmpty else { continue }
                    // Start a new card when a fresh user prompt begins after prior non-banner output
                    // ("每一轮回复就在一张卡片里").
                    if draft.hasNonBannerContent {
                        flushDraft()
                    }
                    let sep = "\n\n"
                    let needed = (draft.isEmpty ? 0 : sep.count) + firstLine.count
                    if !draft.isEmpty && draft.charCount + needed > effectiveMax {
                        flushDraft()
                    }
                    let promptBlock = FeishuClassifiedBlock(
                        category: .userPrompt,
                        lines: [firstLine],
                        lineRange: block.lineRange,
                        toolSummary: nil
                    )
                    if firstLine.count <= effectiveMax {
                        draft.append(text: firstLine, block: promptBlock, separator: sep, isBanner: false, isTool: false)
                    } else {
                        appendSplitBlockLines([firstLine], baseLine: block.lineRange.lowerBound, category: .userPrompt, toolSummary: nil, isTool: false)
                    }

                case .narrative, .interactivePrompt:
                    let text = block.lines.joined(separator: "\n")
                    let sep = "\n\n"
                    let sepLen = draft.isEmpty ? 0 : sep.count
                    let wireDelta = estimatedLinesWireBytes(block.lines, isTool: false) + sepLen
                    if draft.charCount + sepLen + text.count <= effectiveMax,
                       draft.byteCount + sepLen + text.utf8.count <= effectiveMaxBytes,
                       draft.wireByteCount + wireDelta <= effectiveMaxWireBytes {
                        draft.append(text: text, block: block, separator: sep, isBanner: false, isTool: false, wireBytes: wireDelta)
                    } else if draft.isEmpty {
                        appendSplitBlockLines(block.lines, baseLine: block.lineRange.lowerBound, category: block.category, toolSummary: nil, isTool: false)
                    } else {
                        let remaining = effectiveMax - draft.charCount - sepLen
                        // Fill remaining room deterministically only when meaningful room exists AND splitting
                        // either keeps a streaming large block (> effectiveMax) prefix-stable or fits whole lines cleanly.
                        if remaining >= 400 && (text.count > effectiveMax || block.lines.count > 1) {
                            appendSplitBlockLines(block.lines, baseLine: block.lineRange.lowerBound, category: block.category, toolSummary: nil, isTool: false)
                        } else {
                            flushDraft()
                            appendSplitBlockLines(block.lines, baseLine: block.lineRange.lowerBound, category: block.category, toolSummary: nil, isTool: false)
                        }
                    }

                case .thinking:
                    guard displayOptions.showThinkingProcess else { continue }
                    let thinkingLines = substantiveThinkingLines(in: block)
                    guard !thinkingLines.isEmpty else { continue }
                    let cleanedBlock = FeishuClassifiedBlock(
                        category: .thinking,
                        lines: thinkingLines,
                        lineRange: block.lineRange,
                        toolSummary: nil
                    )
                    let text = thinkingLines.joined(separator: "\n")
                    let sep = "\n\n"
                    let sepLen = draft.isEmpty ? 0 : sep.count
                    let wireDelta = estimatedLinesWireBytes(thinkingLines, isTool: false) + thinkingLines.count * 36 + sepLen
                    if draft.charCount + sepLen + text.count <= effectiveMax,
                       draft.byteCount + sepLen + text.utf8.count <= effectiveMaxBytes,
                       draft.wireByteCount + wireDelta <= effectiveMaxWireBytes {
                        draft.append(text: text, block: cleanedBlock, separator: sep, isBanner: false, isTool: false, wireBytes: wireDelta)
                    } else if draft.isEmpty {
                        appendSplitBlockLines(thinkingLines, baseLine: block.lineRange.lowerBound, category: .thinking, toolSummary: nil, isTool: false)
                    } else {
                        let remaining = effectiveMax - draft.charCount - sepLen
                        if remaining >= 400 && (text.count > effectiveMax || thinkingLines.count > 1) {
                            appendSplitBlockLines(thinkingLines, baseLine: block.lineRange.lowerBound, category: .thinking, toolSummary: nil, isTool: false)
                        } else {
                            flushDraft()
                            appendSplitBlockLines(thinkingLines, baseLine: block.lineRange.lowerBound, category: .thinking, toolSummary: nil, isTool: false)
                        }
                    }

                case .timingMeta, .chromeNoise, .toolCall:
                    continue
                }

            case .toolBatch(_, let toolBlocks, _):
                guard !toolBlocks.isEmpty else { continue }
                if !draft.isEmpty && draft.panelCount >= effectiveMaxPanels {
                    flushDraft()
                }
                var registeredPanelInCurrentDraft = false
                for toolBlock in toolBlocks {
                    let toolText = toolBlock.lines.joined(separator: "\n")
                    let sep = draft.lastWasTool ? "\n" : "\n\n"
                    let sepLen = draft.isEmpty ? 0 : sep.count
                    // The batch shows as one collapsed panel: its title is what takes visible room.
                    let panelWeight = registeredPanelInCurrentDraft ? 0 : foldedToolPanelWeight
                    let panelOverhead = registeredPanelInCurrentDraft ? 0 : 360
                    let toolWireBytes = estimatedLinesWireBytes(toolBlock.lines, isTool: true) + sepLen + panelOverhead
                    if draft.charCount + panelWeight <= effectiveMax,
                       draft.byteCount + sepLen + toolText.utf8.count <= effectiveMaxBytes,
                       draft.wireByteCount + toolWireBytes <= effectiveMaxWireBytes {
                        if !registeredPanelInCurrentDraft {
                            draft.panelCount += 1
                            registeredPanelInCurrentDraft = true
                        }
                        draft.append(
                            text: toolText,
                            block: toolBlock,
                            separator: sep,
                            isBanner: false,
                            isTool: true,
                            visibleCharacters: panelWeight,
                            wireBytes: toolWireBytes
                        )
                    } else if draft.isEmpty {
                        draft.panelCount = 1
                        draft.wireByteCount += 360
                        appendSplitBlockLines(toolBlock.lines, baseLine: toolBlock.lineRange.lowerBound, category: .toolCall, toolSummary: toolBlock.toolSummary, isTool: true)
                        registeredPanelInCurrentDraft = true
                    } else {
                        flushDraft()
                        draft.panelCount = 1
                        registeredPanelInCurrentDraft = true
                        let freshWireBytes = estimatedLinesWireBytes(toolBlock.lines, isTool: true) + 360
                        if toolText.utf8.count <= effectiveMaxBytes && freshWireBytes <= effectiveMaxWireBytes {
                            draft.append(
                                text: toolText,
                                block: toolBlock,
                                separator: "",
                                isBanner: false,
                                isTool: true,
                                visibleCharacters: foldedToolPanelWeight,
                                wireBytes: freshWireBytes
                            )
                        } else {
                            draft.wireByteCount += 360
                            appendSplitBlockLines(toolBlock.lines, baseLine: toolBlock.lineRange.lowerBound, category: .toolCall, toolSummary: toolBlock.toolSummary, isTool: true)
                        }
                    }
                }
            }
        }

        flushDraft()
        return segments
    }

    // MARK: - Aggregation & cc-connect-style Coalescing

    private static func buildResult(from blocks: [FeishuClassifiedBlock]) -> FeishuClassificationResult {
        FeishuClassificationResult(blocks: blocks)
    }

    public static func computeMetricsByCategory(
        from blocks: [FeishuClassifiedBlock]
    ) -> [FeishuOutputCategory: FeishuCategoryMetrics] {
        var metrics: [FeishuOutputCategory: FeishuCategoryMetrics] = [:]
        for block in blocks {
            var entry = metrics[block.category] ?? FeishuCategoryMetrics()
            entry.blockCount += 1
            entry.lineCount += block.lines.count
            entry.characterCount += block.characterCount
            metrics[block.category] = entry
        }
        return metrics
    }

    public static func coalesce(
        blocks: [FeishuClassifiedBlock],
        hiding hiddenCategories: Set<FeishuOutputCategory>
    ) -> [FeishuClassifiedCoalescedItem] {
        var coalesced: [FeishuClassifiedCoalescedItem] = []
        var pendingToolBlocks: [FeishuClassifiedBlock] = []

        func flushPendingTools() {
            guard !pendingToolBlocks.isEmpty else { return }
            let summaries = pendingToolBlocks.compactMap(\.toolSummary)
            let foldedTitle = formatFoldedToolBatchTitle(summaries)
            coalesced.append(.toolBatch(tools: summaries, blocks: pendingToolBlocks, foldedTitle: foldedTitle))
            pendingToolBlocks.removeAll(keepingCapacity: true)
        }

        for (idx, block) in blocks.enumerated() {
            if hiddenCategories.contains(block.category) {
                continue
            }
            if block.category == .toolCall {
                pendingToolBlocks.append(block)
            } else if block.category == .chromeNoise,
                      !pendingToolBlocks.isEmpty,
                      block.lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }),
                      idx + 1 < blocks.count,
                      blocks[idx + 1].category == .toolCall {
                continue
            } else {
                flushPendingTools()
                coalesced.append(.block(block))
            }
        }
        flushPendingTools()
        return coalesced
    }

    public static func formatFoldedToolBatchTitle(_ tools: [FeishuClassifiedToolSummary]) -> String {
        guard !tools.isEmpty else { return "🔧 工具调用" }
        var orderedNames: [String] = []
        var countsByName: [String: Int] = [:]
        for tool in tools {
            let name = tool.name.isEmpty ? "tool" : tool.name
            if countsByName[name] == nil {
                orderedNames.append(name)
            }
            countsByName[name, default: 0] += 1
        }
        let breakdown = orderedNames.prefix(4).map { name -> String in
            let c = countsByName[name] ?? 1
            return c > 1 ? "\(name) ×\(c)" : name
        }.joined(separator: ", ")
        let suffix = orderedNames.count > 4 ? ", …" : ""
        return "🔧 工具调用 ×\(tools.count)（\(breakdown)\(suffix)）"
    }

    // MARK: - Line Predicates (Reusing FeishuTerminalOutputSegmenter & FeishuStreamingCardBuilder)

    private static func detectChromeLineIndices(
        _ lines: [String],
        viewportSnapshot: TerminalViewportCursorSnapshot?
    ) -> Set<Int> {
        var indices: Set<Int> = []
        let count = lines.count

        // 1. Leading pre-agent shell history, launch echoes & Cursor CLI startup welcome header
        let preAgentCut = FeishuTerminalOutputSegmenter.preAgentShellPrefixCount(in: lines)
        for k in 0..<preAgentCut {
            indices.insert(k)
        }
        let cursorWelcomeCount = FeishuTerminalOutputSegmenter.cursorStartupWelcomePrefixCount(
            in: lines,
            startingAt: preAgentCut
        )
        for k in preAgentCut..<(preAgentCut + cursorWelcomeCount) {
            indices.insert(k)
        }
        var welcomeScan = preAgentCut + cursorWelcomeCount
        var inWelcomeFence = false
        while welcomeScan < count {
            let trimmed = lines[welcomeScan].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inWelcomeFence.toggle()
                welcomeScan += 1
                continue
            }
            if !inWelcomeFence, !trimmed.isEmpty,
               let end = FeishuTerminalOutputSegmenter.cursorStartupWelcomeBlockEnd(
                   in: lines,
                   from: welcomeScan,
                   requireMetadata: true
               ) {
                for k in welcomeScan..<end {
                    indices.insert(k)
                }
                welcomeScan = end
                continue
            }
            welcomeScan += 1
        }

        // 2. Dismissable callout blocks (`esc to dismiss` promo boxes) & Cursor `┌─ follow-ups ─┐` boxes
        var i = 0
        while i < count {
            if let followUpEnd = FeishuTerminalOutputSegmenter.cursorFollowUpBoxEnd(in: lines, from: i) {
                for k in i..<followUpEnd {
                    indices.insert(k)
                }
                i = followUpEnd
                continue
            }
            guard let firstInner = FeishuTerminalOutputSegmenter.extractBoxedCalloutInner(lines[i]) else {
                i += 1
                continue
            }
            var end = i + 1
            var inners = [firstInner]
            while end < count, (end - i) < 8,
                  let nextInner = FeishuTerminalOutputSegmenter.extractBoxedCalloutInner(lines[end]) {
                inners.append(nextInner)
                end += 1
            }
            if inners.contains(where: { FeishuTerminalOutputSegmenter.matchesRegex($0, FeishuTerminalOutputSegmenter.dismissableCalloutRegex) }) {
                var removeStart = i
                var removeEnd = end
                if removeStart > 0 && FeishuTerminalOutputSegmenter.isHorizontalBorderLine(lines[removeStart - 1]) {
                    removeStart -= 1
                }
                if removeEnd < count && FeishuTerminalOutputSegmenter.isHorizontalBorderLine(lines[removeEnd]) {
                    removeEnd += 1
                }
                for k in removeStart..<removeEnd {
                    indices.insert(k)
                }
                i = removeEnd
            } else {
                i = end
            }
        }

        // 3. Panels open under the composer, also ones a full-screen redraw left mid-capture, with
        //    the footer rows under them (`esc to cancel   auto · <model>`).
        for hintIndex in 0..<count
        where CompiledScreenChrome.shared.isComposerPickerHint(lines[hintIndex].trimmingCharacters(in: .whitespaces)) {
            guard let cutStart = FeishuTerminalOutputSegmenter.composerPickerCutStart(in: lines, tail: hintIndex) else {
                continue
            }
            var end = hintIndex + 1
            while end < count,
                  lines[end].trimmingCharacters(in: .whitespaces).isEmpty
                    || FeishuTerminalOutputSegmenter.isBottomFooterHintLine(lines[end]) {
                end += 1
            }
            for k in cutStart..<end {
                indices.insert(k)
            }
        }

        // 4. Bottom composer (idle placeholder OR actively typing draft) + footer hints
        if let cutStart = FeishuTerminalOutputSegmenter.bottomComposerCursorCutStart(
            in: lines,
            viewportSnapshot: viewportSnapshot
        ) {
            for k in cutStart..<count {
                indices.insert(k)
            }
        }

        var tail = count - 1
        while tail >= 0 && (indices.contains(tail) || lines[tail].trimmingCharacters(in: .whitespaces).isEmpty) {
            if lines[tail].trimmingCharacters(in: .whitespaces).isEmpty {
                indices.insert(tail)
            }
            tail -= 1
        }
        var strippedCursorFooter = false
        if tail >= 0, FeishuTerminalOutputSegmenter.isBareWorkspacePathLine(lines[tail]) {
            var above = tail - 1
            while above >= 0 && (indices.contains(above) || lines[above].trimmingCharacters(in: .whitespaces).isEmpty) {
                above -= 1
            }
            if above >= 0 {
                if FeishuTerminalOutputSegmenter.isAgentStatusLine(lines[above]) {
                    indices.insert(tail)
                    strippedCursorFooter = true
                    tail -= 1
                    while tail >= 0 && (indices.contains(tail) || lines[tail].trimmingCharacters(in: .whitespaces).isEmpty) {
                        if lines[tail].trimmingCharacters(in: .whitespaces).isEmpty { indices.insert(tail) }
                        tail -= 1
                    }
                } else if FeishuTerminalOutputSegmenter.isCursorAllowlistModelLine(lines[above]),
                          FeishuTerminalOutputSegmenter.hasCursorComposerAbove(in: lines, before: above) {
                    for k in above...tail { indices.insert(k) }
                    strippedCursorFooter = true
                    tail = above - 1
                    while tail >= 0 && (indices.contains(tail) || lines[tail].trimmingCharacters(in: .whitespaces).isEmpty) {
                        if lines[tail].trimmingCharacters(in: .whitespaces).isEmpty { indices.insert(tail) }
                        tail -= 1
                    }
                }
            }
        }
        var hintsRemoved = 0
        var bottomRowsRemoved = 0
        while tail >= 0,
              FeishuTerminalOutputSegmenter.isBackgroundTaskStatusRow(lines[tail])
                || (hintsRemoved < 4 && FeishuTerminalOutputSegmenter.isBottomFooterHintLine(lines[tail])) {
            if FeishuTerminalOutputSegmenter.isAgentStatusLine(lines[tail])
                || FeishuTerminalOutputSegmenter.isCursorTaskCountRow(lines[tail]) {
                strippedCursorFooter = true
            }
            if !FeishuTerminalOutputSegmenter.isBackgroundTaskStatusRow(lines[tail]) {
                hintsRemoved += 1
            }
            indices.insert(tail)
            bottomRowsRemoved += 1
            tail -= 1
            while tail >= 0 && lines[tail].trimmingCharacters(in: .whitespaces).isEmpty {
                indices.insert(tail)
                tail -= 1
            }
        }
        var strippedComposer = false
        if tail >= 0,
           let cutStart = FeishuTerminalOutputSegmenter.composerPickerCutStart(in: lines, tail: tail)
            ?? FeishuTerminalOutputSegmenter.bottomComposerBoxCutStart(
                in: lines,
                tail: tail,
                hintsRemoved: bottomRowsRemoved,
                allowBorderlessArrowDraft: strippedCursorFooter
            ) {
            for k in cutStart...tail {
                indices.insert(k)
            }
            strippedComposer = true
            tail = cutStart - 1
            while tail >= 0 && (indices.contains(tail) || lines[tail].trimmingCharacters(in: .whitespaces).isEmpty) {
                if lines[tail].trimmingCharacters(in: .whitespaces).isEmpty { indices.insert(tail) }
                tail -= 1
            }
        }
        if (strippedComposer || strippedCursorFooter), tail >= 0,
           FeishuTerminalOutputSegmenter.isCursorTipLine(lines[tail]) {
            var prev = tail - 1
            while prev >= 0 && (indices.contains(prev) || lines[prev].trimmingCharacters(in: .whitespaces).isEmpty) {
                prev -= 1
            }
            if prev >= 0, CursorActivityProbe.isSpinnerStatusLine(lines[prev].trimmingCharacters(in: .whitespaces)) {
                indices.insert(tail)
                tail = prev
            }
        }
        while tail >= 0, CursorActivityProbe.isSpinnerStatusLine(lines[tail].trimmingCharacters(in: .whitespaces)) {
            indices.insert(tail)
            tail -= 1
            while tail >= 0 && (indices.contains(tail) || lines[tail].trimmingCharacters(in: .whitespaces).isEmpty) {
                if lines[tail].trimmingCharacters(in: .whitespaces).isEmpty { indices.insert(tail) }
                tail -= 1
            }
        }

        return indices
    }

    private static let slashCommandPromptRegex: NSRegularExpression = compileStaticRegex(
        #"^[>❯›]\s+/[A-Za-z][\w:.-]*(?:\s.*)?$"#
    )
    /// agy's note after a slash-command panel closes; it can outlive its `> /command` row when that
    /// row scrolls out of the capture.
    private static let exitedSlashCommandRegex: NSRegularExpression = compileStaticRegex(
        #"^⎿\s+Exited /[\w:.-]+ command$"#
    )

    /// A slash command the agent handles itself (`> /model` answered only by `⎿ Model set to …` or
    /// `⎿ Exited /model command`) changes terminal settings and starts no turn, so the command and
    /// its result are chrome. A slash command followed by anything else (a skill or custom command
    /// that runs a turn) stays.
    private static func hideLocalSlashCommands(
        _ lines: [String],
        categories: inout [FeishuOutputCategory],
        tools: inout [FeishuClassifiedToolSummary?]
    ) {
        var idx = 0
        while idx < lines.count {
            guard categories[idx] == .userPrompt,
                  FeishuTerminalOutputSegmenter.matchesRegex(lines[idx], slashCommandPromptRegex) else {
                idx += 1
                continue
            }
            var cursor = idx + 1
            while cursor < lines.count && categories[cursor] == .userPrompt {
                cursor += 1
            }
            var lastResult: Int?
            var onlyExitedNotes = true
            while cursor < lines.count {
                let trimmed = lines[cursor].trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || categories[cursor] == .chromeNoise {
                    cursor += 1
                    continue
                }
                guard categories[cursor] == .toolCall, tools[cursor] == nil,
                      lastResult != nil || trimmed.hasPrefix("⎿") else { break }
                lastResult = cursor
                onlyExitedNotes = onlyExitedNotes && FeishuTerminalOutputSegmenter.matchesRegex(trimmed, exitedSlashCommandRegex)
                cursor += 1
            }
            // `Exited /x command` closes a panel, which never runs a turn, whatever follows it.
            if let lastResult, onlyExitedNotes || cursor == lines.count || categories[cursor] == .userPrompt {
                for k in idx...lastResult {
                    categories[k] = .chromeNoise
                    tools[k] = nil
                }
            }
            idx = max(cursor, idx + 1)
        }
        for idx in lines.indices
        where categories[idx] == .toolCall
            && FeishuTerminalOutputSegmenter.matchesRegex(lines[idx].trimmingCharacters(in: .whitespaces), exitedSlashCommandRegex) {
            categories[idx] = .chromeNoise
            tools[idx] = nil
        }
    }

    private static func isStartupBannerStart(_ raw: String) -> Bool {
        let stripped = raw.trimmingCharacters(in: .whitespaces)
        return FeishuTerminalOutputSegmenter.matchesRegex(stripped, FeishuTerminalOutputSegmenter.startupBannerHeadlineRegex)
    }

    private static func isTopLevelPromptLine(in lines: [String], at index: Int) -> Bool {
        guard index >= 0, index < lines.count else { return false }
        let raw = lines[index]
        guard !raw.hasPrefix(" "), !raw.hasPrefix("\t") else { return false }
        guard raw.hasPrefix("> ") || raw.hasPrefix("❯ ") || raw.hasPrefix("› ") else { return false }
        let rest = String(raw.dropFirst()).trimmingCharacters(in: .whitespaces)
        return !rest.isEmpty && !FeishuTerminalOutputSegmenter.isNumberedMenuChoice(in: lines, at: index)
    }

    private static func stripInvisibleScalars(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { invisibleClassifierScalars.contains($0) }) else {
            return raw
        }
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { !invisibleClassifierScalars.contains($0) }))
    }

    private static func stripLeadingScalarPrefixes(
        _ raw: String,
        in charset: CharacterSet
    ) -> (hadPrefix: Bool, body: String) {
        let cleaned = stripInvisibleScalars(raw).trimmingCharacters(in: .whitespaces)
        var scalars = cleaned.unicodeScalars
        var strippedAny = false
        while let first = scalars.first {
            if charset.contains(first) {
                strippedAny = true
                scalars.removeFirst()
            } else if strippedAny && CharacterSet.whitespaces.contains(first) {
                scalars.removeFirst()
            } else {
                break
            }
        }
        return (strippedAny, String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces))
    }

    private static func unwrapEmphasisAndBrackets(_ raw: String) -> String {
        var current = raw.trimmingCharacters(in: .whitespaces)
        let pairs: [(String, String)] = [
            ("**", "**"),
            ("__", "__"),
            ("*", "*"),
            ("_", "_"),
            ("[", "]"),
            ("(", ")")
        ]
        var changed = true
        while changed {
            changed = false
            for (open, close) in pairs {
                if current.count > open.count + close.count,
                   current.hasPrefix(open),
                   current.hasSuffix(close) {
                    current = String(current.dropFirst(open.count).dropLast(close.count))
                        .trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
        }
        return current
    }

    private static let thinkingDurationHeaderRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:thought\s+(?:for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h|hr|hrs|min|mins|sec|secs)\s*)+|\(\s*(?:<\s*)?\d+(?:\.\d+)?\s*(?:ms|s|m|h)[^)]*\))|reasoned\s+for\s+(?:<\s*)?(?:\d+(?:\.\d+)?\s*(?:ms|s|m|h)\s*)+)"#,
        options: [.caseInsensitive]
    )

    private static let inlineThinkingLabelPrefixRegex: NSRegularExpression = compileStaticRegex(
        #"^(?:thinking(?:\s+process)?|reasoning)\s*:\s*"#,
        options: [.caseInsensitive]
    )

    /// Extracts substantive reasoning lines from a `.thinking` block, normalizing each kept line to
    /// the canonical Track A `  💭 <text>` form while stripping bare duration headers (`Thought for 6s`)
    /// and transient spinner rows (`✽ Thinking…`) so enabling thinking output stays clean and
    /// round-trips idempotently through re-classification.
    public static func substantiveThinkingLines(in block: FeishuClassifiedBlock) -> [String] {
        guard block.category == .thinking else { return [] }
        var kept: [String] = []
        for rawLine in block.lines {
            if let normalized = extractSubstantiveThinkingLine(rawLine) {
                kept.append(normalized)
            }
        }
        return kept
    }

    private static func extractSubstantiveThinkingLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if isIndentedThinkingSummaryLine(line, trimmed: trimmed) {
            let summary = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            return summary.isEmpty ? nil : "  💭 \(summary)"
        }
        let unboxed = FeishuTerminalOutputSegmenter.extractBoxedCalloutInner(trimmed) ?? trimmed
        let cleaned = stripInvisibleScalars(unboxed).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty,
              !FeishuTerminalOutputSegmenter.isHorizontalBorderLine(cleaned),
              !isBrailleSpinnerStatusLine(cleaned),
              !isSpinnerThinkingLine(cleaned),
              !isTimingMetaLine(cleaned),
              !isTransientStatusChromeLine(cleaned),
              !isTransientTipChromeLine(cleaned) else {
            return nil
        }

        if isExplicitThinkingHeader(cleaned) {
            let (_, withoutGlyphs) = stripLeadingScalarPrefixes(cleaned, in: leadingUIGlyphScalars)
            let unwrapped = unwrapEmphasisAndBrackets(withoutGlyphs)
            if FeishuTerminalOutputSegmenter.matchesRegex(unwrapped, thinkingDurationHeaderRegex) {
                return nil
            }
            if let match = inlineThinkingLabelPrefixRegex.firstMatch(
                in: unwrapped,
                range: NSRange(unwrapped.startIndex..., in: unwrapped)
            ),
               let range = Range(match.range, in: unwrapped) {
                let rest = String(unwrapped[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard !rest.isEmpty, rest != "...", rest != "…" else { return nil }
                return "  💭 \(rest)"
            }
            if cleaned.hasPrefix("∴ ") || cleaned.hasPrefix("∴\t") {
                let afterSymbol = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespaces)
                let unwrappedAfter = unwrapEmphasisAndBrackets(afterSymbol)
                if !unwrappedAfter.isEmpty,
                   !FeishuTerminalOutputSegmenter.matchesRegex(unwrappedAfter, thinkingLineRegex),
                   unwrappedAfter != "...",
                   unwrappedAfter != "…" {
                    return "  💭 \(unwrappedAfter)"
                }
            }
            return nil
        }

        return "  💭 \(cleaned)"
    }

    /// Classifies Track A's indented `  💭 <summary>` thinking-summary lines as `.thinking`
    /// while leaving collapsed duration headers (`💭 Thought (6s, 772 tokens)`) recognized as
    /// non-substantive `.thinking` headers.
    private static func isIndentedThinkingSummaryLine(_ line: String, trimmed: String) -> Bool {
        guard line.hasPrefix("  ") || line.hasPrefix("\t"),
              trimmed.hasPrefix("💭 ") else {
            return false
        }
        let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return false }
        return !FeishuTerminalOutputSegmenter.matchesRegex(
            unwrapEmphasisAndBrackets(body),
            thinkingDurationHeaderRegex
        )
    }

    private static func isExplicitThinkingHeader(_ trimmed: String) -> Bool {
        let cleaned = stripInvisibleScalars(trimmed).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return false }
        if cleaned.hasPrefix("∴ ") || cleaned.hasPrefix("∴\t") || cleaned == "∴" {
            return true
        }
        let (_, withoutGlyphs) = stripLeadingScalarPrefixes(cleaned, in: leadingUIGlyphScalars)
        let unwrapped = unwrapEmphasisAndBrackets(withoutGlyphs)
        return FeishuTerminalOutputSegmenter.matchesRegex(unwrapped, thinkingLineRegex)
    }

    private static func isSpinnerThinkingLine(_ trimmed: String) -> Bool {
        let cleaned = stripInvisibleScalars(trimmed).trimmingCharacters(in: .whitespaces)
        guard let first = cleaned.unicodeScalars.first, spinnerCharSet.contains(first) else {
            return false
        }
        let (_, rest) = stripLeadingScalarPrefixes(cleaned, in: spinnerCharSet)
        if rest.isEmpty || rest.hasSuffix("…") || rest.hasSuffix("...") {
            return true
        }
        return FeishuTerminalOutputSegmenter.matchesRegex(unwrapEmphasisAndBrackets(rest), thinkingLineRegex)
    }

    private static func isThinkingLine(_ trimmed: String) -> Bool {
        isExplicitThinkingHeader(trimmed) || isSpinnerThinkingLine(trimmed)
    }

    private static func isTimingMetaLine(_ trimmed: String) -> Bool {
        let (_, withoutGlyphs) = stripLeadingScalarPrefixes(trimmed, in: leadingUIGlyphScalars)
        let unwrapped = unwrapEmphasisAndBrackets(withoutGlyphs)
        return FeishuTerminalOutputSegmenter.matchesRegex(unwrapped, timingMetaRegex)
    }

    private static func isTreeSubline(_ trimmed: String) -> Bool {
        FeishuTerminalOutputSegmenter.matchesRegex(trimmed, FeishuTerminalOutputSegmenter.treeSublineRegex)
    }

    /// A row that starts with any Unicode Braille pattern (U+2800–U+28FF, covering both the 6-dot `⠋⠙⠹`
    /// and 8-dot `⣾⣽⣻⢿` spinner sets) followed by whitespace, or the bare spinner glyph alone.
    public static func isBrailleSpinnerStatusLine(_ trimmed: String) -> Bool {
        FeishuTerminalOutputSegmenter.isBrailleSpinnerStatusLine(trimmed)
    }

    private static func isTransientStatusChromeLine(_ trimmed: String) -> Bool {
        let (_, withoutGlyphs) = stripLeadingScalarPrefixes(trimmed, in: leadingUIGlyphScalars)
        guard !withoutGlyphs.isEmpty else { return false }
        return FeishuTerminalOutputSegmenter.matchesRegex(withoutGlyphs, transientStatusChromeRegex)
    }

    private static func isTransientTipChromeLine(_ trimmed: String) -> Bool {
        let cleaned = stripInvisibleScalars(trimmed).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return false }
        if FeishuTerminalOutputSegmenter.matchesRegex(cleaned, transientTreeTipRegex) {
            return true
        }
        let (_, withoutTreeOrGlyphs) = stripLeadingScalarPrefixes(
            cleaned,
            in: leadingTreeOrUIGlyphScalars
        )
        return FeishuTerminalOutputSegmenter.matchesRegex(withoutTreeOrGlyphs, transientKnownTipRegex)
    }

    public static func isInteractivePromptLine(trimmed: String) -> Bool {
        FeishuTerminalOutputSegmenter.isInteractivePromptLine(trimmed: trimmed)
    }

    private static func isRecordBulletNarrative(line: String, trimmed: String) -> Bool {
        guard !line.hasPrefix(" ") && !line.hasPrefix("\t") else { return false }
        return line.hasPrefix("⏺") || line.hasPrefix("●") || line.hasPrefix("• ")
    }

    private static func isToolCallLine(_ line: String, trimmed: String) -> Bool {
        extractToolSummary(line: line, trimmed: trimmed) != nil
    }

    private static func matchesProseSafeBulletToolBody(_ body: String) -> Bool {
        FeishuTerminalOutputSegmenter.matchesRegex(body, FeishuTerminalOutputSegmenter.toolCallParensRegex)
            || FeishuTerminalOutputSegmenter.matchesRegex(body, agyStrictPastToolRegex)
            || (FeishuTerminalOutputSegmenter.matchesRegex(body, agyPastOrPresentToolRegex)
                && FeishuTerminalOutputSegmenter.matchesRegex(body, bareToolArtifactHintRegex))
    }

    private static func matchesStrictToolBody(_ body: String) -> Bool {
        FeishuTerminalOutputSegmenter.isToolHeaderBody(body)
            || matchesProseSafeBulletToolBody(body)
    }

    private static func extractToolSummary(line: String, trimmed: String) -> FeishuClassifiedToolSummary? {
        let cleaned = stripInvisibleScalars(trimmed).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        guard !isTransientStatusChromeLine(cleaned) else { return nil }
        let leadingSpaces = line.prefix { $0 == " " }.count
        guard leadingSpaces <= 8 else { return nil }

        // 1. Unambiguous action / spinner / disclosure / checkmark / arrow tool prefixes
        // (`⠋ Reading Foo.swift`, `▸ Read`, `✔ Read`, `→ Read ...`).
        let actionStripped = stripLeadingScalarPrefixes(cleaned, in: actionToolGlyphScalars)
        if actionStripped.hadPrefix {
            let body = actionStripped.body
            guard !body.isEmpty else { return nil }
            if matchesProseSafeBulletToolBody(body)
                || FeishuTerminalOutputSegmenter.matchesRegex(body, iconBareToolVerbRegex) {
                return parseToolHeader(body: body, sourceLine: line)
            }
            return nil
        }

        // 2. Standard bullet-prefixed tool headers (`⏺ Read(...)`, `● Bash(...)`, `• Ran ...`).
        // Keep matching strict on `• ` so ordinary markdown/bullet prose (`• Read the docs`) never folds.
        for prefix in ["⏺", "●", "• "] where cleaned.hasPrefix(prefix) {
            let body = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return nil }
            let matched = (prefix == "• ")
                ? matchesProseSafeBulletToolBody(body)
                : matchesStrictToolBody(body)
            if matched {
                return parseToolHeader(body: body, sourceLine: line)
            }
            return nil
        }

        // 3. Arrow tool (`→ Read ...`) fallback when regex handles spacing nuances
        if FeishuTerminalOutputSegmenter.matchesRegex(cleaned, FeishuTerminalOutputSegmenter.arrowToolRegex) {
            let body = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parseToolHeader(body: body, sourceLine: line)
        }

        // 4. Bare top-level / slightly-indented tool status lines (`read_file ...`, `Reading "foo.swift"`, `Ran git status`)
        if leadingSpaces <= 4, matchesStrictToolBody(cleaned) {
            return parseToolHeader(body: cleaned, sourceLine: line)
        }

        return nil
    }

    private static func parseToolHeader(body: String, sourceLine: String) -> FeishuClassifiedToolSummary {
        if let openParen = body.firstIndex(of: "("),
           body.hasSuffix(")") {
            let name = String(body[..<openParen]).trimmingCharacters(in: .whitespaces)
            let detailStart = body.index(after: openParen)
            let detailEnd = body.index(before: body.endIndex)
            let detail = detailStart <= detailEnd
                ? FeishuTranscriptExtractor.truncateInline(String(body[detailStart..<detailEnd]), maxLength: 60)
                : ""
            return FeishuClassifiedToolSummary(name: name, detail: detail, sourceLine: sourceLine)
        }
        let parts = body.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        let name = parts.first.map(String.init) ?? "tool"
        let detail = parts.count > 1
            ? FeishuTranscriptExtractor.truncateInline(String(parts[1]), maxLength: 60)
            : ""
        return FeishuClassifiedToolSummary(name: name, detail: detail, sourceLine: sourceLine)
    }
}
