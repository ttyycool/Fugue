import SwiftUI

/// Chronological interleaved timeline renderer matching the Feishu Dual-Track chronological flow:
/// renders `.thinking` steps as rows among the tool calls around them, contiguous `.tool` bursts
/// along a subtle timeline rail with expandable ANSI command output, `.commentary` narration where it
/// occurred, and full `.text` Markdown deliverables in exact chronological sequence.
public struct DeckChronologicalTurnStepsView: View {
    public let turn: DeckTranscriptTurn
    public let agentName: String
    public let isWorkingLastTurn: Bool
    public let palette: DeckPalette

    typealias Segment = DeckTurnSegment

    public init(
        turn: DeckTranscriptTurn,
        agentName: String,
        isWorkingLastTurn: Bool = false,
        palette: DeckPalette
    ) {
        self.turn = turn
        self.agentName = agentName
        self.isWorkingLastTurn = isWorkingLastTurn
        self.palette = palette
    }

    private var segments: [Segment] { DeckTurnSegment.segments(for: turn) }

    public var body: some View {
        let segs = segments
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(segs.enumerated()), id: \.element.id) { idx, seg in
                DeckTurnSegmentView(
                    segment: seg,
                    isActiveTail: isWorkingLastTurn && idx == segs.count - 1,
                    palette: palette
                )
                .equatable()
            }
        }
    }
}

/// One step of the agent's work: a thought or a tool call, a row of the work log.
struct DeckWorkItem: Equatable {
    enum Kind: Equatable {
        case thought(String)
        case tool(DeckToolSummary)
    }
    let key: String
    let kind: Kind
}

/// One stretch of a turn: a remark, a run of work (thoughts and tool calls), or a piece of the
/// answer.
enum DeckTurnSegment: Identifiable {
    case commentary(id: String, text: String)
    case work(id: String, items: [DeckWorkItem])
    case text(id: String, text: String)

    var id: String {
        switch self {
        case .commentary(let id, _): return id
        case .work(let id, _): return id
        case .text(let id, _): return id
        }
    }

    var isWork: Bool {
        if case .work = self { return true }
        return false
    }

    /// A turn's steps in order, with consecutive thoughts and tool calls gathered into one run:
    /// a thought is a row among the calls around it, as in t3code, not a card that splits them.
    static func segments(for turn: DeckTranscriptTurn) -> [DeckTurnSegment] {
        var out: [DeckTurnSegment] = []
        var toolBatch: [DeckWorkItem] = []

        func flushToolBatch() {
            guard !toolBatch.isEmpty else { return }
            out.append(.work(id: "tools-\(toolBatch[0].key)", items: toolBatch))
            toolBatch.removeAll()
        }
        func nonEmpty(_ text: String?) -> String? {
            let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        for step in turn.resolvedSteps {
            switch step.kind {
            case .thinking:
                if let text = nonEmpty(step.text) { toolBatch.append(DeckWorkItem(key: step.id, kind: .thought(text))) }
            case .commentary:
                flushToolBatch()
                if let text = nonEmpty(step.text) { out.append(.commentary(id: step.id, text: text)) }
            case .tool:
                if let tool = step.tool { toolBatch.append(DeckWorkItem(key: step.id, kind: .tool(tool))) }
            case .text:
                flushToolBatch()
                if let text = nonEmpty(step.text) { out.append(.text(id: step.id, text: text)) }
            }
        }
        flushToolBatch()
        return out
    }

    func showsTheSame(as other: DeckTurnSegment) -> Bool {
        switch (self, other) {
        case (.commentary(let a, let x), .commentary(let b, let y)),
             (.text(let a, let x), .text(let b, let y)):
            return a == b && x == y
        case (.work(let a, let x), .work(let b, let y)):
            return a == b && x == y
        default:
            return false
        }
    }
}

/// Draws one segment, and is skipped when a refresh brings the same segment again.
///
/// A working turn is refreshed every time the agent takes a step. Without this, each refresh
/// rebuilt and measured every segment of the turn, hundreds of them in a long turn, which
/// held the main thread for a quarter of a second per step.
struct DeckTurnSegmentView: View, Equatable {
    let segment: DeckTurnSegment
    let isActiveTail: Bool
    let palette: DeckPalette

    /// The conversation's selection; the segment's texts register under its id.
    @Environment(\.deckMessageSelectionScope) private var selectionScope

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isActiveTail == rhs.isActiveTail
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.segment.showsTheSame(as: rhs.segment)
    }

    var body: some View {
        content
            .deckMessageSelectionPath(selectionScope, segment.id)
    }

    @ViewBuilder
    private var content: some View {
        switch segment {
        case .commentary(_, let text):
            // The bar is drawn over the remark once it is laid out, so it runs the whole of a
            // remark of several paragraphs (Gemini's titled summaries); beside it in a stack,
            // it stopped partway down.
            DeckMarkdownView(markdown: text, palette: palette)
                .opacity(0.84)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(palette.borderStrong)
                        .frame(width: 2)
                        .padding(.vertical, 3)
                }
        case .work(_, let items):
            DeckInlineToolClusterView(
                items: items,
                isWorking: isActiveTail,
                palette: palette
            )
            // Tool rows keep their own selection and clicks; a drag beside them selects nothing.
            .deckMessageSelectionBarrier("work")
        case .text(_, let text):
            DeckMarkdownView(markdown: text, palette: palette)
        }
    }
}

struct DeckInlineToolClusterView: View {
    let items: [DeckWorkItem]
    let isWorking: Bool
    let palette: DeckPalette

    @Environment(\.deckRowPlacement) private var placement
    @Environment(\.deckMessageSelectionScope) private var selectionScope
    @State private var showAllInBurst = false
    @State private var fold = DeckFold()
    /// Rows the user toggled relative to their initial disclosure state.
    @State private var toggledToolKeys: Set<String> = []

    /// The first 3 and the last 2 stay shown; the middle folds only when that hides at least 3
    /// steps (a "show 1 more" button takes as much room as the step it hides).
    static let shownHead = 3
    static let shownTail = 2
    static let minimumFolded = 3

    static func foldedCount(toolCount: Int) -> Int {
        let hidden = toolCount - shownHead - shownTail
        return hidden >= minimumFolded ? hidden : 0
    }

    var body: some View {
        let tools = items
        let foldable = Self.foldedCount(toolCount: tools.count)
        let hiddenCount = showAllInBurst ? 0 : foldable
        let headCount = hiddenCount > 0 ? Self.shownHead : tools.count

        VStack(alignment: .leading, spacing: 4) {
            ForEach(tools.prefix(headCount), id: \.key) { item in
                if showAllInBurst && foldable > 0 && item.key == tools[Self.shownHead].key {
                    // The first step that folds.
                    row(item).deckReportsFoldTop(fold)
                } else {
                    row(item)
                }
                if showAllInBurst && foldable > 0 && item.key == tools[tools.count - Self.shownTail - 1].key {
                    // Under the last step that folds, where the "show more" button was.
                    Button {
                        // The folding steps are above the button: it stays under the pointer
                        // when they start above the screen.
                        placement?.keepInPlace(collapsing: true, fold: fold.place)
                        showAllInBurst = false
                    } label: {
                        burstButtonLabel("收起中间 \(foldable) 步", symbol: "chevron.up.circle")
                    }
                    .buttonStyle(.plain)
                    .deckReportsFoldEnd(fold)
                }
            }

            if hiddenCount > 0 {
                Button {
                    // In place and unanimated, like every expansion in a conversation row.
                    placement?.keepInPlace(collapsing: false)
                    showAllInBurst = true
                } label: {
                    burstButtonLabel("展开其余 \(hiddenCount) 步", symbol: "ellipsis.circle")
                }
                .buttonStyle(.plain)

                ForEach(tools.suffix(Self.shownTail), id: \.key) { item in
                    row(item)
                }
            }
        }
        .padding(.leading, 14)
        .padding(.vertical, 3)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(isWorking ? palette.accent.opacity(0.5) : palette.borderStrong.opacity(0.65))
                .frame(width: 1.5)
                .padding(.leading, 5)
                .padding(.vertical, 3)
        }
    }

    private func burstButtonLabel(_ text: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10.5))
            Text(text)
                .font(.system(size: 11.2, weight: .medium))
        }
        .foregroundStyle(palette.accent)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func row(_ item: DeckWorkItem) -> some View {
        switch item.kind {
        case .tool(let tool):
            // Edit stays collapsed by default even when its diff arrives on a later refresh.
            let opensByDefault = !(tool.fileChanges ?? []).isEmpty && tool.displayName != "Edit"
            let isExpanded = toggledToolKeys.contains(item.key) != opensByDefault
            DeckInlineToolRowView(tool: tool, isExpanded: isExpanded, palette: palette) { opensAt in
                toggleTool(item.key, collapsing: isExpanded, opensAt: opensAt)
            }
        case .thought(let text):
            let isExpanded = toggledToolKeys.contains(item.key)
            DeckThoughtRowView(
                text: text,
                isExpanded: isExpanded,
                isActive: isWorking && item.key == items.last?.key,
                palette: palette,
                onToggle: { opensAt in toggleTool(item.key, collapsing: isExpanded, opensAt: opensAt) },
                onCollapseFromEnd: { place in toggleTool(item.key, collapsing: true, fold: place) }
            )
            .deckMessageSelectionPath(selectionScope, item.key)
        }
    }

    private func toggleTool(_ key: String, collapsing: Bool, fold: DeckFoldPlace? = nil, opensAt: CGFloat? = nil) {
        // The row stays where it is (it no longer follows the bottom while it opens). The
        // conversation eases it to its new height, opening from the row clicked down
        // (`DeckConversationListView.Growth`); a SwiftUI animation here moved the whole row down
        // and back up. A collapse from the end moves the conversation by the height that folds.
        placement?.keepInPlace(collapsing: collapsing, fold: fold, opensAt: collapsing ? nil : opensAt)
        if toggledToolKeys.contains(key) {
            toggledToolKeys.remove(key)
        } else {
            toggledToolKeys.insert(key)
        }
    }
}

/// A thought as a row of the work log, like t3code's: the brain where a tool's icon is, the
/// thought itself on one line (cut off at the end), and the whole of it below when opened.
struct DeckThoughtRowView: View {
    let text: String
    let isExpanded: Bool
    let isActive: Bool
    let palette: DeckPalette
    /// With where the thought opens in its row (`DeckOpening`).
    let onToggle: (CGFloat?) -> Void
    /// The "收起" under a long thought, with where the thought and the button are in the
    /// viewport; `onToggle` without it.
    var onCollapseFromEnd: ((DeckFoldPlace?) -> Void)?

    @State private var fold = DeckFold()
    @State private var opening = DeckOpening()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { onToggle(opening.bottom) } label: {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: "brain")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isActive ? palette.accent : palette.fgTertiary)
                        .frame(width: 14)
                    Group {
                        if isExpanded {
                            Text(isActive ? "正在思考" : "思考")
                                .font(.system(size: 12, weight: .semibold))
                        } else {
                            Text(Self.preview(text))
                                .font(.system(size: 12))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .foregroundStyle(palette.fgSecondary)
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(palette.fgTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 2.5)
            .deckReportsOpening(opening)

            if isExpanded {
                // Under the text of the line, past the icon.
                VStack(alignment: .leading, spacing: 4) {
                    DeckMarkdownView(markdown: text, palette: palette)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // A long thought closes from its end too, so reading it through does not
                    // mean scrolling back up to its line.
                    if Self.isLong(text) {
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                if let onCollapseFromEnd { onCollapseFromEnd(fold.place) } else { onToggle(nil) }
                            } label: {
                                Text("收起")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.accent)
                            }
                            .buttonStyle(.plain)
                            .deckReportsFoldEnd(fold)
                        }
                    }
                }
                .padding(.leading, 21)
                .deckReportsFoldTop(fold)
                .transition(.opacity)
            }
        }
    }

    static func isLong(_ text: String) -> Bool {
        text.count > 600 || text.reduce(0) { $1.isNewline ? $0 + 1 : $0 } >= 8
    }

    /// The thought as one line of plain text: Markdown marks dropped, lines joined.
    static func preview(_ text: String, limit: Int = 600) -> String {
        var lines: [Substring] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.drop { $0 == " " || $0 == "\t" }
            if line.hasPrefix("```") { continue }
            while line.first == "#" || line.first == ">" { line = line.dropFirst() }
            for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) { line = line.dropFirst(2) }
            lines.append(line)
        }
        var out = lines.joined(separator: " ")
        for mark in ["**", "__", "`"] { out = out.replacingOccurrences(of: mark, with: "") }
        out = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return out.count > limit ? String(out.prefix(limit)) : out
    }
}

private struct DeckInlineToolRowView: View {
    let tool: DeckToolSummary
    let isExpanded: Bool
    let palette: DeckPalette
    /// With where the call's output opens in its row (`DeckOpening`).
    let onToggle: (CGFloat?) -> Void

    @State private var opening = DeckOpening()

    private var changes: [DeckToolFileChange] { tool.fileChanges ?? [] }
    private var todos: [DeckToolTodo] { tool.todos ?? [] }

    private var output: String? {
        guard let out = tool.output, !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // An edit's own diff says what happened; its result text ("The file … has been
        // updated") only matters when it failed.
        if !changes.isEmpty && tool.isError != true { return nil }
        return out
    }

    private var commandIsLong: Bool {
        !tool.detailIsFilePath && (tool.detail.count > 72 || tool.detail.contains("\n"))
    }

    private var hasExpandableBody: Bool {
        !changes.isEmpty || !todos.isEmpty || commandIsLong || output != nil || subagentLog != nil
    }

    /// The subagent's own log, when it is on this Mac.
    private var subagentLog: String? {
        guard let path = tool.subagentLog, FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    private var additions: Int { changes.reduce(0) { $0 + $1.additions } }
    private var deletions: Int { changes.reduce(0) { $0 + $1.deletions } }

    @Environment(\.openURL) private var openURL

    /// What the call's subject opens in the Preview tab: the file it read or wrote, or the page
    /// it fetched.
    private var previewURL: URL? {
        if changes.count > 1 { return nil }
        if let path = changes.first?.path ?? (tool.detailIsFilePath ? tool.detail : nil) {
            return DeckMarkdownLinks.pathURL(path)
        }
        return DeckPreviewTarget.webURL(tool.detail)
    }

    private func toggle() {
        guard hasExpandableBody else { return }
        onToggle(opening.bottom)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // The subject is a link of its own when it can be previewed; the rest of the line
            // expands and collapses the row.
            HStack(alignment: .center, spacing: 7) {
                Button(action: toggle) {
                    leadingHeader.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if let previewURL {
                    Button {
                        openURL(previewURL)
                    } label: {
                        subject.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .deckLinkPointer()
                    .deckLinkTarget(previewURL)
                    // A click opens the side panel; ⌘-click a web address in the browser
                    // (`DeckLinkClick`); a right-click opens the link's menu.
                    .help(DeckLinkMenuItem.isWeb(previewURL) ? "在右侧预览（⌘-点按在浏览器中打开）" : "在右侧预览")
                }
                Button(action: toggle) {
                    trailingHeader(includingSubject: previewURL == nil).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2.5)
            .help(tool.hint ?? "")
            .deckReportsOpening(opening)

            if isExpanded && hasExpandableBody {
                VStack(alignment: .leading, spacing: 6) {
                    if !todos.isEmpty {
                        DeckToolTodoListView(todos: todos, palette: palette)
                    }
                    ForEach(changes) { change in
                        DeckToolDiffView(change: change, showsPath: changes.count > 1, palette: palette)
                    }
                    if let subagentLog {
                        DeckSubagentStepsView(
                            path: subagentLog,
                            title: tool.detail,
                            running: tool.resultSummary?.contains("后台运行中") == true,
                            palette: palette
                        )
                    }
                    if isShell, commandIsLong || output != nil {
                        shellCard
                    } else {
                        if commandIsLong {
                            DeckCommandText(command: tool.detail, isShell: false, palette: palette)
                        }
                        if let out = output {
                            outputText(out)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(palette.codeBg, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardStroke, lineWidth: 1))
                        }
                    }
                }
                // The row's child: lined up with the row's text, with a guide down from under its
                // icon. At the icon's own edge, the body read as the next row rather than this
                // row's detail.
                .padding(.leading, Self.bodyIndent)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(palette.border)
                        .frame(width: 1)
                        .padding(.leading, Self.guideX)
                        .padding(.vertical, 1)
                }
                // It fades in where it ends up, under its row: sliding in from the top drew it
                // over the row and the text above, then moved it down.
                .transition(.opacity)
            }
        }
    }

    /// The body starts where the row's name does: the 14 pt icon and the 7 pt after it.
    static let bodyIndent: CGFloat = 21
    /// The guide runs down the middle of the icon's 14 pt column.
    static let guideX: CGFloat = 6.5

    private var isShell: Bool { tool.displayName == "Bash" }

    private var cardStroke: Color { tool.isError == true ? palette.red.opacity(0.45) : palette.border }

    private func outputText(_ out: String) -> some View {
        Text(
            DeckANSIParser.attributedString(
                from: out,
                defaultForeground: palette.terminalFg,
                defaultBackground: palette.codeBg,
                isDark: palette.isDark,
                maxCharacters: 10_000
            )
        )
        .font(.system(size: 11.3, design: .monospaced))
        .lineSpacing(3)
        .deckSelectableText()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A shell call as a terminal shows it: `$ command`, a rule, then what it printed. The command
    /// alone above its output read as two things.
    private var shellCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeckCommandText(command: tool.detail, isShell: true, palette: palette)

            if let out = output {
                Rectangle().fill(palette.border).frame(height: 1)
                outputText(out)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
        }
        .background(palette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(cardStroke, lineWidth: 1))
    }

    private var leadingHeader: some View {
        HStack(alignment: .center, spacing: 7) {
            Image(systemName: tool.sfSymbol)
                .font(.system(size: 10.5))
                .foregroundStyle(tool.isError == true ? palette.red : palette.fgTertiary)
                .frame(width: 14)

            Text(tool.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func trailingHeader(includingSubject: Bool) -> some View {
        HStack(alignment: .center, spacing: 7) {
            if includingSubject {
                subject
            }

            if let summary = tool.resultSummary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if !changes.isEmpty && (additions > 0 || deletions > 0) {
                HStack(spacing: 4) {
                    if additions > 0 { Text("+\(additions)").foregroundStyle(palette.green) }
                    if deletions > 0 { Text("−\(deletions)").foregroundStyle(palette.red) }
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 4)

            if let dur = tool.durationMs, dur > 0 {
                Text(dur >= 60_000 ? "\(dur / 60_000)m\((dur / 1000) % 60)s"
                     : dur >= 1000 ? String(format: "%.1fs", Double(dur) / 1000.0) : "\(dur)ms")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
            }

            if let exitCode = tool.exitCode {
                badge("exit \(exitCode)", color: exitCode == 0 ? palette.green : palette.red)
            } else if tool.isError == true {
                badge("失败", color: palette.red)
            }

            if hasExpandableBody {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.fgTertiary)
            }
        }
    }

    /// What the call acted on: a file as its name with the folder dimmed, several files as a
    /// count, otherwise the command or query.
    @ViewBuilder
    private var subject: some View {
        if changes.count > 1 {
            Text("\(changes.count) 个文件")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
        } else if let path = changes.first?.path ?? (tool.detailIsFilePath ? tool.detail : nil) {
            let name = (path as NSString).lastPathComponent
            let dir = (path as NSString).deletingLastPathComponent
            HStack(spacing: 5) {
                Text(name)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                if !dir.isEmpty && dir != "." {
                    Text(dir)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
        } else if !tool.detail.isEmpty {
            Text(tool.detail.replacingOccurrences(of: "\n", with: " "))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.fgTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

/// What a long command shows before the rest of it is asked for. A script passed to the shell can
/// be hundreds of lines, and a call that changed files opens by itself, to show its diff.
/// The web page follows the same rule (`cmdFold` in `palette.js`) with the start of the command
/// the server sends it (`thin_tool`), so the characters shown are no more than those.
struct DeckCommandFold: Equatable {
    let preview: String
    /// 0 when the command is one long line, cut within it.
    let hiddenLines: Int

    static let previewLines = 6
    static let previewCharacters = 400

    /// nil for a command that shows whole: folding hides three lines at least.
    init?(_ command: String) {
        let lines = command.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > Self.previewLines + 2 || command.count > Self.previewCharacters + 300 else { return nil }
        var preview = lines.prefix(Self.previewLines).joined(separator: "\n")
        if preview.count > Self.previewCharacters { preview = preview.prefix(Self.previewCharacters) + "…" }
        self.preview = preview
        hiddenLines = lines.count - preview.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}

/// A call's command, a long one with its first lines and a button for the rest, like a diff.
private struct DeckCommandText: View {
    let command: String
    /// In a terminal's card, after a `$`.
    let isShell: Bool
    let palette: DeckPalette

    @State private var showAll = false
    @State private var fold = DeckFold()
    @Environment(\.deckRowPlacement) private var placement

    var body: some View {
        let folded = DeckCommandFold(command)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isShell {
                    Text("$")
                        .foregroundStyle(palette.fgTertiary)
                }
                Text(showAll ? command : folded?.preview ?? command)
                    .foregroundStyle(palette.fgSecondary)
                    .deckSelectableText()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(alignment: .topLeading) {
                        // Where the lines that fold start: under the first ones, laid out as they
                        // are above. The command stays one text, so it is selected in one go.
                        if showAll, let folded {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(folded.preview).hidden()
                                Color.clear.frame(height: 0).deckReportsFoldTop(fold)
                            }
                            .accessibilityHidden(true)
                        }
                    }
            }
            .font(.system(size: isShell ? 11.3 : 11.5, weight: isShell ? .medium : .regular, design: .monospaced))
            .lineSpacing(isShell ? 3 : 0)
            .padding(.horizontal, isShell ? 10 : 0)
            .padding(.vertical, isShell ? 7 : 0)

            if let folded {
                let footer = Button {
                    // As in a diff: opening, what is on screen stays where it is; closing from
                    // below the first lines, the button stays under the pointer.
                    placement?.keepInPlace(collapsing: showAll, fold: showAll ? fold.place : nil)
                    showAll.toggle()
                } label: {
                    DeckFoldFooterLabel(
                        text: showAll ? "收起" : folded.hiddenLines > 0 ? "显示其余 \(folded.hiddenLines) 行" : "显示全部",
                        symbol: showAll ? "chevron.up" : "chevron.down",
                        palette: palette
                    )
                }
                .buttonStyle(.plain)
                .background(isShell ? palette.codeHeaderBg : .clear)
                if showAll { footer.deckReportsFoldEnd(fold) } else { footer }
            }
        }
    }
}

/// The button under a part shown with its first lines only.
private struct DeckFoldFooterLabel: View {
    let text: String
    let symbol: String
    let palette: DeckPalette

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .semibold))
            Text(text)
                .font(.system(size: 10.8, weight: .medium))
        }
        .foregroundStyle(palette.accent)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

/// An edit as `git diff` prints it: removed lines red, added lines green, both line numbers in
/// the gutter. Long diffs open with their first lines and a button for the rest.
struct DeckToolDiffView: View {
    let change: DeckToolFileChange
    let showsPath: Bool
    let palette: DeckPalette

    @State private var showAll = false
    @State private var fold = DeckFold()
    @Environment(\.deckRowPlacement) private var placement

    static let previewLines = 14

    struct Line: Identifiable {
        enum Kind { case context, addition, deletion, separator }
        let id: Int
        let kind: Kind
        let old: Int?
        let new: Int?
        let text: String
    }

    /// The diff's lines with their numbers, a separator between hunks.
    static func lines(for change: DeckToolFileChange) -> [Line] {
        var out: [Line] = []
        for (index, hunk) in change.hunks.enumerated() {
            if index > 0 {
                let header = (hunk.oldStart != nil || hunk.newStart != nil)
                    ? "@@ -\(hunk.oldStart ?? 0) +\(hunk.newStart ?? 0) @@" : "⋯"
                out.append(Line(id: out.count, kind: .separator, old: nil, new: nil, text: header))
            }
            var old = hunk.oldStart
            var new = hunk.newStart
            for raw in hunk.lines {
                let text = String(raw.dropFirst()).replacingOccurrences(of: "\t", with: "    ")
                switch raw.first {
                case "+":
                    out.append(Line(id: out.count, kind: .addition, old: nil, new: new, text: text))
                    new = new.map { $0 + 1 }
                case "-":
                    out.append(Line(id: out.count, kind: .deletion, old: old, new: nil, text: text))
                    old = old.map { $0 + 1 }
                default:
                    out.append(Line(id: out.count, kind: .context, old: old, new: new, text: text))
                    old = old.map { $0 + 1 }
                    new = new.map { $0 + 1 }
                }
            }
        }
        return out
    }

    var body: some View {
        let all = Self.lines(for: change)
        let visible = showAll ? all : Array(all.prefix(Self.previewLines))
        let hidden = all.count - visible.count + change.omittedLines
        let numbered = change.hunks.contains { $0.oldStart != nil || $0.newStart != nil }
        let widest = all.reduce(0) { max($0, $1.old ?? 0, $1.new ?? 0) }
        let gutterWidth = CGFloat(max(2, String(widest).count)) * 6.4 + 2

        VStack(alignment: .leading, spacing: 0) {
            if showsPath {
                HStack(spacing: 6) {
                    Text(change.path)
                        .font(.system(size: 10.8, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        if change.additions > 0 { Text("+\(change.additions)").foregroundStyle(palette.green) }
                        if change.deletions > 0 { Text("−\(change.deletions)").foregroundStyle(palette.red) }
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.codeHeaderBg)
                Rectangle().fill(palette.border).frame(height: 1)
            }

            ForEach(visible) { line in
                if showAll && line.id == Self.previewLines {
                    // The first line that folds.
                    row(line, numbered: numbered, gutterWidth: gutterWidth).deckReportsFoldTop(fold)
                } else {
                    row(line, numbered: numbered, gutterWidth: gutterWidth)
                }
            }

            if hidden > 0 && !showAll && all.count > visible.count {
                Button {
                    // In place: what is on screen stays where it is, the rest opens below it.
                    placement?.keepInPlace(collapsing: false)
                    showAll = true
                } label: {
                    DeckFoldFooterLabel(text: "显示其余 \(hidden) 行", symbol: "chevron.down", palette: palette)
                }
                .buttonStyle(.plain)
                .background(palette.codeHeaderBg)
            } else if showAll && all.count > Self.previewLines {
                // Back to the first lines. When the lines that fold start above the screen,
                // the button stays under the pointer, so what was read is not left above a diff
                // that shrank under it.
                Button {
                    placement?.keepInPlace(collapsing: true, fold: fold.place)
                    showAll = false
                } label: {
                    DeckFoldFooterLabel(
                        text: change.omittedLines > 0 ? "收起（其余 \(change.omittedLines) 行未显示）" : "收起",
                        symbol: "chevron.up",
                        palette: palette
                    )
                }
                .buttonStyle(.plain)
                .background(palette.codeHeaderBg)
                .deckReportsFoldEnd(fold)
            } else if change.omittedLines > 0 {
                Text("其余 \(change.omittedLines) 行未显示")
                    .font(.system(size: 10.8))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(palette.codeHeaderBg)
            }
        }
        .background(palette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private func row(_ line: Line, numbered: Bool, gutterWidth: CGFloat) -> some View {
        if line.kind == .separator {
            Text(line.text)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.accent.opacity(0.8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(palette.accent.opacity(0.06))
        } else {
            let tint: Color? = line.kind == .addition ? palette.green : (line.kind == .deletion ? palette.red : nil)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                if numbered {
                    HStack(spacing: 0) {
                        Text(line.old.map(String.init) ?? "")
                            .frame(width: gutterWidth, alignment: .trailing)
                        Text(line.new.map(String.init) ?? "")
                            .frame(width: gutterWidth + 4, alignment: .trailing)
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary.opacity(0.8))
                    .padding(.trailing, 4)
                }
                Text(line.kind == .addition ? "+" : (line.kind == .deletion ? "-" : " "))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tint ?? palette.fgTertiary)
                    .frame(width: 14)
                Text(line.text.isEmpty ? " " : line.text)
                    .font(.system(size: 11.2, design: .monospaced))
                    .foregroundStyle(palette.fg.opacity(line.kind == .context ? 0.78 : 1))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 8)
            }
            .padding(.vertical, 1.5)
            .padding(.leading, numbered ? 0 : 4)
            .background(line.kind == .addition ? palette.diffAddBg : (line.kind == .deletion ? palette.diffDelBg : Color.clear))
        }
    }
}

/// The agent's to-do list as it wrote it, done items struck through.
private struct DeckToolTodoListView: View {
    let todos: [DeckToolTodo]
    let palette: DeckPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(todos.enumerated()), id: \.offset) { _, todo in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: todo.status == "completed" ? "checkmark.circle.fill"
                        : (todo.status == "in_progress" ? "circle.inset.filled" : "circle"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(todo.status == "completed" ? palette.green
                            : (todo.status == "in_progress" ? palette.accent : palette.fgTertiary))
                    Text(todo.text)
                        .font(.system(size: 12, weight: todo.status == "in_progress" ? .medium : .regular))
                        .foregroundStyle(todo.status == "completed" ? palette.fgTertiary : palette.fgSecondary)
                        .strikethrough(todo.status == "completed", color: palette.fgTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBg.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.border.opacity(0.85), lineWidth: 1))
    }
}

/// Legacy single-block collapsible WorkLog (kept for compatibility).
public struct DeckWorkLogView: View {
    public let thinking: String?
    public let tools: [DeckToolSummary]
    public let isWorking: Bool
    public let palette: DeckPalette

    @State private var isExpanded: Bool = false
    @State private var showThinkingDetail: Bool = false
    @State private var expandedToolIDs: Set<String> = []
    @State private var hoveredHeader: Bool = false

    public init(
        thinking: String?,
        tools: [DeckToolSummary],
        isWorking: Bool = false,
        palette: DeckPalette
    ) {
        self.thinking = thinking
        self.tools = tools
        self.isWorking = isWorking
        self.palette = palette
    }

    private var hasThinking: Bool {
        if let thinking { return !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return false
    }

    public var body: some View {
        if hasThinking || !tools.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Group {
                            if isWorking {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.72)
                            } else {
                                Image(systemName: !tools.isEmpty ? "wrench.and.screwdriver" : "brain")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.fgTertiary)
                            }
                        }
                        .frame(width: 16, height: 16)

                        Text(summaryLabel)
                            .font(.system(size: 12.2, weight: .medium))
                            .foregroundStyle(hoveredHeader ? palette.fg : palette.fgSecondary)
                            .lineLimit(1)

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.fgTertiary)

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(hoveredHeader ? palette.hoverBg : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .onHover { hoveredHeader = $0 }

                if isExpanded {
                    VStack(alignment: .leading, spacing: 4) {
                        if let thinking, hasThinking {
                            DeckThoughtRowView(
                                text: thinking,
                                isExpanded: showThinkingDetail,
                                isActive: false,
                                palette: palette
                            ) { _ in showThinkingDetail.toggle() }
                        }
                        ForEach(Array(tools.enumerated()), id: \.offset) { idx, tool in
                            let key = "\(idx)-\(tool.id)"
                            DeckInlineToolRowView(
                                tool: tool,
                                isExpanded: expandedToolIDs.contains(key),
                                palette: palette
                            ) { _ in
                                withAnimation(.easeInOut(duration: 0.14)) {
                                    if expandedToolIDs.contains(key) {
                                        expandedToolIDs.remove(key)
                                    } else {
                                        expandedToolIDs.insert(key)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.leading, 22)
                    .padding(.vertical, 2)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(palette.borderStrong.opacity(0.6))
                            .frame(width: 1.5)
                            .padding(.leading, 11)
                            .padding(.vertical, 4)
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    private var summaryLabel: String {
        var parts: [String] = []
        if hasThinking { parts.append("思考过程") }
        if !tools.isEmpty { parts.append("\(tools.count) 步工具调用") }
        let joined = parts.joined(separator: " · ")
        return isWorking ? "正在执行 · \(joined)" : joined
    }
}

/// What a subagent did, read from its own log: its steps, as compact rows under the call that
/// started it. Read when the row opens, and again every few seconds while the subagent runs.
private struct DeckSubagentStepsView: View {
    let path: String
    /// What it was asked to do, in a few words (the call's description).
    let title: String
    let running: Bool
    let palette: DeckPalette

    @Environment(\.deckOpenSubagent) private var openSubagent

    @State private var steps: [DeckTimelineStep] = []
    @State private var loaded = false
    @State private var expandedIDs: Set<String> = []

    /// Enough to follow it; the oldest are summed up.
    private static let shownSteps = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(header)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                if let openSubagent {
                    Button {
                        openSubagent(path, title)
                    } label: {
                        HStack(spacing: 2) {
                            Text("查看完整过程")
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                    }
                    .buttonStyle(.plain)
                    .deckLinkPointer()
                }
            }
            ForEach(steps.suffix(Self.shownSteps)) { step in
                row(step)
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.border).frame(width: 1.5)
        }
        .task(id: "\(path)|\(running)") {
            await load()
            while running && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await load()
            }
        }
    }

    private var header: String {
        guard loaded else { return "子代理过程 · 读取中…" }
        let toolCount = steps.filter { $0.kind == .tool }.count
        let hidden = max(0, steps.count - Self.shownSteps)
        return "子代理过程 · \(toolCount) 次工具" + (hidden > 0 ? " · 前 \(hidden) 步未显示" : "")
            + (running ? " · 运行中" : "")
    }

    @ViewBuilder
    private func row(_ step: DeckTimelineStep) -> some View {
        if step.kind == .tool, let tool = step.tool {
            DeckInlineToolRowView(
                tool: tool,
                isExpanded: expandedIDs.contains(step.id),
                palette: palette,
                onToggle: { _ in
                    if expandedIDs.contains(step.id) { expandedIDs.remove(step.id) } else { expandedIDs.insert(step.id) }
                }
            )
        } else if let text = step.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            Text(text)
                .font(.system(size: 11.5, design: step.kind == .thinking ? .default : .default))
                .italic(step.kind == .thinking)
                .foregroundStyle(step.kind == .text ? palette.fgSecondary : palette.fgTertiary)
                .lineLimit(step.kind == .text ? 8 : 3)
                .deckSelectableText()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func load() async {
        let url = URL(fileURLWithPath: path)
        let next = await Task.detached(priority: .utility) { () -> [DeckTimelineStep] in
            let turns = DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: url) ?? []
            // Its task is the call's own prompt, already shown on hover; the steps are what it did.
            return turns.filter { $0.kind == .assistant }.flatMap(\.resolvedSteps)
        }.value
        if next != steps { steps = next }
        if !loaded { loaded = true }
    }
}
