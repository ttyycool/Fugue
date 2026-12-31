import AppKit
import SwiftUI

// MARK: - Opening a subagent from deep inside a row

private struct DeckOpenSubagentKey: EnvironmentKey {
    static let defaultValue: ((_ logPath: String, _ title: String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Shows a subagent's log read-only (set by the window; nil where nothing can show it).
    var deckOpenSubagent: ((_ logPath: String, _ title: String) -> Void)? {
        get { self[DeckOpenSubagentKey.self] }
        set { self[DeckOpenSubagentKey.self] = newValue }
    }

    /// Where the rows read the logs of the subagents their calls started.
    var deckSubagentLogs: DeckSubagentLogs {
        get { self[DeckSubagentLogsKey.self] }
        set { self[DeckSubagentLogsKey.self] = newValue }
    }
}

private struct DeckSubagentLogsKey: EnvironmentKey {
    static let defaultValue = DeckSubagentLogs.thisMac
}

// MARK: - The conversation's strip

/// Under the conversation, what the agent has running apart from its own turn: "等待 2 个后台
/// agent 完成" while Claude Code waits on its subagents, the finished turn's background work, or
/// (under "思考中") what runs beside it. Subagents open read-only.
///
/// Part of the conversation's bottom item, like the working strip ("思考中" by a still brain):
/// still glyphs only (no `ProgressView`, no animated symbol, no working dots), the elapsed time
/// ticking once a second. The sidebar and the header's pill show the working dots / the working
/// spinner for these states, as for an agent at work.
struct DeckBackgroundWorkStrip: View {
    let work: DeckBackgroundWork
    let agentName: String
    /// When the agent's turn started, for the waiting phase's elapsed time.
    let since: Date?
    let palette: DeckPalette
    /// Whether a subagent's log can be opened here (it is on this Mac).
    let canOpen: (DeckBackgroundTask) -> Bool
    let onOpen: (DeckBackgroundTask) -> Void

    static let shownTasks = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header
            let shown = work.tasks.prefix(Self.shownTasks)
            ForEach(Array(shown.enumerated()), id: \.offset) { _, task in
                taskRow(task)
            }
            if work.tasks.count > shown.count {
                Text("还有 \(work.tasks.count - shown.count) 项")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgTertiary)
                    .padding(.leading, 37)
            }
        }
        .padding(.vertical, work.phase == .alongside ? 0 : 5)
    }

    private var helpText: String {
        switch work.phase {
        case .waitingForAgents:
            return "\(agentName) 自己这一步已完成，正在等后台 agent 跑完再继续"
        case .turnEnded:
            return "这些任务完成时，\(agentName) 会收到通知并可能继续工作"
        case .alongside:
            return "\(agentName) 在工作，这些任务在后台同时运行"
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(alignment: .center, spacing: 7) {
            Image(systemName: headerSymbol)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgTertiary)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(headerText)
                .font(.system(size: work.phase == .alongside ? 11.5 : 12, weight: work.phase == .alongside ? .regular : .medium))
                .foregroundStyle(work.phase == .alongside ? palette.fgTertiary : palette.fgSecondary)
                .lineLimit(1)
            if work.phase == .waitingForAgents, let since {
                TimelineView(.periodic(from: since, by: 1.0)) { ctx in
                    let secs = max(0, Int(ctx.date.timeIntervalSince(since)))
                    Text(secs < 60 ? "\(secs)s" : "\(secs / 60)m \(secs % 60)s")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
        // Lined up with the working strip and the work log's icons.
        .padding(.leading, 14)
        .padding(.vertical, work.phase == .alongside ? 1 : 2)
        // On the header only: the rows below carry no tooltip.
        .deckHelp(helpText)
    }

    private var headerSymbol: String {
        switch work.phase {
        // Work branched off the agent: what it waits on, or what runs beside it.
        case .waitingForAgents, .alongside: return "arrow.triangle.branch"
        case .turnEnded: return "checkmark.circle"
        }
    }

    private var headerText: String {
        switch work.phase {
        case .waitingForAgents: return work.summary
        case .turnEnded: return "\(agentName) 本轮已结束，后台仍有 \(work.countsLabel) 在运行"
        case .alongside: return work.summary
        }
    }

    /// Pixels one nesting level moves a row right: the icon's width and the row's spacing, so a
    /// child's `└` sits under its parent's icon.
    static let nestingStep: CGFloat = 23
    /// Levels drawn at most; deeper ones line up with the last.
    static let maxShownDepth = 4

    @ViewBuilder
    private func taskRow(_ task: DeckBackgroundTask) -> some View {
        let openable = task.isOpenableAgent && canOpen(task)
        let depth = min(max(task.depth, 0), Self.maxShownDepth)
        let row = HStack(spacing: 7) {
            if depth > 0 {
                // Claude Code's own connector for a subagent's subagent.
                Text("└")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            Image(systemName: symbol(task.kind))
                .font(.system(size: 9.5))
                .foregroundStyle(task.kind == .agent ? palette.accent : palette.fgTertiary)
                .frame(width: 16)
            Text(task.title.isEmpty ? "后台任务" : task.title)
                .font(.system(size: 11.5))
                .foregroundStyle(openable ? palette.fgSecondary : palette.fgTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(kindLabel(task.kind))
                .font(.system(size: 10))
                .foregroundStyle(palette.fgTertiary)
                .fixedSize()
            Spacer(minLength: 6)
            if openable {
                // The same quiet chevron a work-log row ends with: the whole row opens it.
                Image(systemName: "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.fgTertiary)
            }
        }
        .padding(.leading, 21 + CGFloat(max(depth - 1, 0)) * Self.nestingStep)
        .padding(.trailing, 6)
        .padding(.vertical, 2.5)
        .contentShape(Rectangle())

        if openable {
            // The whole row is the button; no tooltip, said to VoiceOver instead.
            Button { onOpen(task) } label: { row }
                .buttonStyle(DeckBackgroundRowButtonStyle(palette: palette))
                .deckLinkPointer()
                .accessibilityLabel("\(task.title.isEmpty ? "后台任务" : task.title)，\(task.depth > 0 ? "由上一个 subagent 启动的 subagent" : "subagent")")
                .accessibilityHint("打开这个 subagent 的过程")
        } else {
            row
        }
    }

    private func symbol(_ kind: DeckBackgroundTask.Kind) -> String {
        switch kind {
        case .agent: return "sparkles"
        case .shell: return "terminal"
        case .other: return "circle.dotted"
        }
    }

    private func kindLabel(_ kind: DeckBackgroundTask.Kind) -> String {
        switch kind {
        case .agent: return "subagent"
        case .shell: return "shell"
        case .other: return "任务"
        }
    }
}

private struct DeckBackgroundRowButtonStyle: ButtonStyle {
    let palette: DeckPalette
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? palette.selectedBg : (hovered ? palette.hoverBg : Color.clear))
            )
            .onHover { hovered = $0 }
    }
}

// MARK: - A subagent's conversation, read-only

/// A subagent's own conversation (`subagents/agent-<id>.jsonl`), drawn by the conversation's own
/// rows, read-only. Re-read every 2 s while the subagent runs.
struct DeckSubagentTranscriptView: View {
    let ref: DeckSubagentRef
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onClose: () -> Void

    @State private var turns: [DeckTranscriptTurn] = []
    @State private var meta: DeckSubagentMeta?
    @State private var loaded = false
    @State private var taskExpanded = false
    @State private var selectableRowID: String?
    @State private var lastModified: Date?
    /// Whether it still runs, when a remote host's server tells it.
    @State private var servedRunning: Bool?

    /// For a probe: the content as read, with no reading of its own.
    var preloaded: (turns: [DeckTranscriptTurn], meta: DeckSubagentMeta?)? = nil

    private var shownTurns: [DeckTranscriptTurn] { preloaded?.turns ?? turns }
    private var shownMeta: DeckSubagentMeta? { preloaded?.meta ?? meta }

    private var isRunning: Bool {
        if shownMeta?.finished == true { return false }
        if let servedRunning { return servedRunning }
        if store.isSubagentRunning(agentID: ref.agentID) { return true }
        // Not one of the tab's records (a subagent's own subagent): a log still being written.
        guard shownMeta != nil, let lastModified else { return false }
        return Date().timeIntervalSince(lastModified) < 90
    }

    private var title: String {
        let fromMeta = shownMeta?.description.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromMeta.isEmpty { return fromMeta }
        return ref.title.isEmpty ? "Subagent" : ref.title
    }

    /// The task the subagent was given: its first prompt.
    private var taskTurn: DeckTranscriptTurn? {
        shownTurns.first.flatMap { $0.kind == .user ? $0 : nil }
    }

    private var bodyTurns: [DeckTranscriptTurn] {
        taskTurn == nil ? shownTurns : Array(shownTurns.dropFirst())
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(palette.border)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let task = taskTurn {
                            taskCard(task)
                        }
                        if !loaded && preloaded == nil {
                            Text("读取中…")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgTertiary)
                        } else if bodyTurns.isEmpty {
                            Text(isRunning ? "还没有记录任何步骤" : "没有记录到步骤")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgTertiary)
                        }
                        let rows = DeckConversationRow.rows(for: bodyTurns, lastTurnIsWorking: isRunning, cache: nil)
                        ForEach(rows) { row in
                            rowView(row)
                        }
                        Color.clear.frame(height: 12).id("subagent-bottom")
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                }
                .onChange(of: loaded) { _, isLoaded in
                    if isLoaded { proxy.scrollTo("subagent-bottom", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        proxy.scrollTo("subagent-bottom", anchor: .bottom)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            .frame(width: 26, height: 26)
                            .background(palette.raisedBg, in: Circle())
                            .overlay(Circle().stroke(palette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("到最新")
                    .padding(14)
                }
            }
        }
        .background(palette.canvasBg)
        .task(id: ref.logPath) {
            guard preloaded == nil else { return }
            await load()
            while !Task.isCancelled && isRunning {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await load()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(width: 26, height: 26)
                .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            statusPill
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 24, height: 24)
                    .background(palette.hoverBg, in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .deckHelp("关闭 (Esc)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var subtitle: String {
        var parts = ["Subagent"]
        if let type = shownMeta?.agentType, !type.isEmpty { parts.append(type) }
        if let model = shownMeta?.model, !model.isEmpty { parts.append(model) }
        return parts.joined(separator: " · ")
    }

    private var statusPill: some View {
        let running = isRunning
        return HStack(spacing: 5) {
            Circle()
                .fill(running ? palette.accent : palette.green)
                .frame(width: 6, height: 6)
            Text(running ? "运行中" : "已结束")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(running ? palette.accent : palette.green)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background((running ? palette.accent : palette.green).opacity(0.13), in: Capsule())
    }

    private func taskCard(_ turn: DeckTranscriptTurn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("任务")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                Spacer()
                if turn.text.count > 320 || turn.text.filter({ $0 == "\n" }).count > 5 {
                    Button(taskExpanded ? "收起" : "展开") { taskExpanded.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                }
            }
            Text(turn.text)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.fgSecondary)
                .lineSpacing(3)
                .lineLimit(taskExpanded ? nil : 6)
                .deckSelectableText()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(palette.userBubbleBg, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private func rowView(_ row: DeckConversationRow) -> some View {
        Group {
            switch row.content {
            case .turn(let turn):
                if turn.kind == .user {
                    // A later message to the subagent (SendMessage): shown, not editable.
                    HStack {
                        Spacer(minLength: 72)
                        Text(turn.text)
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fg)
                            .lineSpacing(3)
                            .deckSelectableText()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.userBubbleBg, in: RoundedRectangle(cornerRadius: 13))
                    }
                } else {
                    DeckTimelineTurnRow(
                        turn: turn,
                        agentName: title,
                        isWorkingLastTurn: false,
                        palette: palette,
                        onQuote: { txt in store.addQuote(txt, author: title, isExcerpt: false) },
                        onPointerEnter: { selectableRowID = row.id }
                    )
                }
            case .assistant(let chunk):
                DeckAssistantChunkRow(
                    chunk: chunk,
                    agentName: title,
                    palette: palette,
                    onQuote: { txt in
                        let excerpt = DeckTextSelection.selectedText(within: txt)
                        store.addQuote(excerpt ?? txt, author: title, isExcerpt: excerpt != nil)
                    },
                    onPointerEnter: { selectableRowID = row.id }
                )
                .equatable()
            }
        }
        .padding(.top, row.continuesTurn ? -8 : 0)
        .environment(\.deckTextSelectable, selectableRowID == row.id)
    }

    private func load() async {
        // A read that failed (a remote host out of reach) leaves what is shown.
        if let read = await ref.logs.read(ref.logPath) {
            if read.turns != turns { turns = read.turns }
            if read.meta != meta { meta = read.meta }
            if read.lastModified != lastModified { lastModified = read.lastModified }
            if read.running != servedRunning { servedRunning = read.running }
        }
        if !loaded { loaded = true }
    }
}
