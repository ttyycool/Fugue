import FugueStatusGlyphs
import SwiftUI

/// The agent's to-do list (`activity.todos`), docked above the composer in the family of the
/// plan checklist and the `/btw` card: a header with "待办 3/7" and a thin bar, then the items in
/// the agent's order with a filled check (done, muted and struck through), a half circle (in
/// progress, accent, its active text) or an empty circle (pending). Cancelled items are left out.
///
/// Folded, it is one line: the progress and the item worked on. It starts folded for a long
/// list, a finished one ("全部完成", until the next turn), one left from an earlier turn, or while
/// a question or a side question needs the room (`AgentTodoCardRule`); the user's toggle wins.
struct DeckTodoCard: View {
    let todos: DeckRowTodos
    let folded: Bool
    let palette: DeckPalette
    let onToggle: () -> Void
    /// Loads the history of the items' status changes (`block.todos`).
    let loadHistory: () async throws -> AgentTodosResult

    @State private var showsHistory = false

    /// An unfolded list longer than this scrolls.
    static let scrollAbove = 10

    private var list: AgentTodoList { todos.list }
    private var allDone: Bool { list.isComplete }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if !folded {
                items
                if let explanation = list.explanation?.trimmingCharacters(in: .whitespacesAndNewlines), !explanation.isEmpty {
                    Text(explanation)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(2)
                        .padding(.leading, 21)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck-todo-card")
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 7) {
            Button(action: onToggle) {
                HStack(spacing: 7) {
                    Image(systemName: allDone ? "checkmark.circle.fill" : "checklist")
                        .font(.system(size: 11.5))
                        .foregroundStyle(allDone ? palette.green : palette.accent)
                        .frame(width: 14)
                    Text(allDone ? "全部完成" : "待办")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fg)
                    Text(list.progressText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                    DeckTodoProgressBar(fraction: list.fraction, fill: allDone ? palette.green : palette.accent,
                                        track: palette.fg.opacity(palette.isDark ? 0.14 : 0.08))
                        .frame(width: 48, height: 3)
                    if folded, !allDone, let headline = list.headline {
                        Image(systemName: AgentTodoStatus.in_progress.symbolName)
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.accent)
                            .padding(.leading, 3)
                        Text(headline)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("待办 \(list.progressText)" + (list.headline.map { "，正在：\($0)" } ?? ""))
            .accessibilityHint(folded ? "展开全部待办" : "收起待办")

            if !folded {
                Button { showsHistory.toggle() } label: {
                    Text("查看变更记录")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgTertiary)
                }
                .buttonStyle(.plain)
                .deckLinkPointer()
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                    DeckTodoHistoryView(palette: palette, load: loadHistory)
                }
                .accessibilityIdentifier("deck-todo-history-button")
            }
            Button(action: onToggle) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
    }

    // MARK: Items

    @ViewBuilder
    private var items: some View {
        let shown = list.shownItems
        let rows = VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, item in
                DeckTodoItemRow(item: item, palette: palette)
            }
        }
        if shown.count > Self.scrollAbove {
            ScrollView(.vertical) { rows.frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: CGFloat(Self.scrollAbove) * 19)
        } else {
            rows
        }
    }
}

/// One item: its mark, then its text (the active text while it is worked on).
struct DeckTodoItemRow: View {
    let item: AgentTodoItem
    let palette: DeckPalette

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: item.status.symbolName)
                .font(.system(size: 10.5, weight: item.status == .pending ? .regular : .medium))
                .foregroundStyle(markColor)
                .frame(width: 14)
            Text(item.shownText)
                .font(.system(size: 12, weight: item.status == .in_progress ? .medium : .regular))
                .foregroundStyle(textColor)
                .strikethrough(item.status == .completed, color: palette.fgTertiary.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .frame(height: 15)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.status.label)：\(item.shownText)")
    }

    private var markColor: Color {
        switch item.status {
        case .completed: return palette.green.opacity(0.75)
        case .in_progress: return palette.accent
        case .pending, .cancelled: return palette.fgTertiary.opacity(0.8)
        }
    }

    private var textColor: Color {
        switch item.status {
        case .completed: return palette.fgTertiary
        case .in_progress: return palette.accent
        case .pending, .cancelled: return palette.fgSecondary
        }
    }
}

/// A thin progress bar: a track and its filled part.
struct DeckTodoProgressBar: View {
    let fraction: Double
    let fill: Color
    let track: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(fill).frame(width: max(fraction > 0 ? geo.size.height : 0, geo.size.width * fraction))
            }
        }
        .accessibilityHidden(true)
    }
}

/// When each item changed this session (`block.todos`), newest first: the time, what happened
/// and the item.
struct DeckTodoHistoryView: View {
    let palette: DeckPalette
    let load: () async throws -> AgentTodosResult

    @State private var changes: [AgentTodoChange]?
    @State private var failure: String?

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("待办变更记录")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.fg)
            if let failure {
                Text(failure).font(.system(size: 11.5)).foregroundStyle(palette.fgTertiary)
            } else if let changes {
                if changes.isEmpty {
                    Text("这次会话里还没有变更").font(.system(size: 11.5)).foregroundStyle(palette.fgTertiary)
                } else {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(changes.reversed().enumerated()), id: \.offset) { _, change in
                                DeckTodoHistoryRow(change: change, time: Self.time.string(from: Date(timeIntervalSince1970: Double(change.at_ms) / 1000)),
                                                   palette: palette)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("读取中…").font(.system(size: 11.5)).foregroundStyle(palette.fgTertiary)
                }
            }
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .task {
            do {
                changes = try await load().history
            } catch {
                failure = "读不到变更记录：\(error.localizedDescription)"
            }
        }
    }
}

struct DeckTodoHistoryRow: View {
    let change: AgentTodoChange
    let time: String
    let palette: DeckPalette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(time)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.fgTertiary)
            Image(systemName: (change.to ?? .cancelled).symbolName)
                .font(.system(size: 10))
                .foregroundStyle(change.to == .completed ? palette.green : change.to == .in_progress ? palette.accent : palette.fgTertiary)
                .frame(width: 12)
            Text(change.summary)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .fixedSize()
            Text(change.text)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fg)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A row's to-do progress beside its working dots: a small checklist mark and "3/7", in the
/// row's quiet ink.
struct DeckTodoRowProgress: View {
    let text: String
    let palette: DeckPalette
    var selected = false

    var body: some View {
        HStack(spacing: 2.5) {
            DeckSidebarSymbols.todo.image
            Text(text)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
        }
        .foregroundStyle(palette.fg.opacity(selected ? 0.6 : 0.45))
        .fixedSize()
        .accessibilityLabel("待办 \(text)")
        .accessibilityIdentifier("deck-todo-row-progress")
    }
}
