import AppKit
import SwiftUI

/// The Changes tab's files, a card each. Only the cards in view are built, and of those only the
/// lines in view: `DeckDiffCards` knows where everything lies, so the scroll bar tells the truth
/// whatever is built.
struct DeckDiffFileList: View {
    let store: DeckStore
    let files: [DeckParsedDiffFile]
    let palette: DeckPalette

    @State private var viewportHeight: CGFloat = 800
    /// The width of a card; 0 until the list has been laid out once.
    @State private var cardWidth: CGFloat = 0
    @State private var scrollBarHeight = Self.shownScrollBarHeight
    /// The files whose long hunks show every line. Kept here: a card out of view is gone.
    @State private var showingAllLines: Set<String> = []
    /// Counts up when scrolling reaches cards or lines that are not built.
    @State private var scrolledOn = 0
    @State private var memory = Memory()

    private static let scrollSpace = "deck.inspector.diff"

    /// What the list keeps between redraws, which views do not observe.
    private final class Memory {
        var scrollTop: CGFloat = 0
        private var last: DeckDiffCards?

        func cards(for input: DeckDiffCards.Input) -> DeckDiffCards {
            if let last, last.follows(input) { return last }
            let cards = DeckDiffCards(input, after: last)
            last = cards
            return cards
        }
    }

    /// The height of a scroll bar that is always there (System Settings, or a mouse plugged in): it
    /// takes room below the lines, where one that comes and goes floats over them.
    private static var shownScrollBarHeight: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    var body: some View {
        let collapsed = store.collapsedDiffFileIDs
        let wraps = store.diffWrapLines && DeckDiffCards.canWrap(files)
        let cards = memory.cards(for: DeckDiffCards.Input(
            files: files,
            collapsed: collapsed,
            showingAllLines: showingAllLines,
            // Otherwise no height follows from it.
            width: wraps || scrollBarHeight > 0 ? cardWidth : 0,
            wraps: wraps,
            scrollBarHeight: scrollBarHeight
        ))
        let _ = scrolledOn
        let built = cards.built(scrollTop: memory.scrollTop, viewportHeight: viewportHeight)

        ScrollView {
            VStack(spacing: 0) {
                Color.clear.frame(height: cards.tops[built.first?.index ?? 0])
                ForEach(built) { card in
                    let file = files[card.index]
                    let rows = cards.rows(of: card.index)
                    DeckDiffFileCard(
                        store: store,
                        file: file,
                        isCollapsed: collapsed.contains(file.id),
                        rows: rows,
                        builtRows: card.rows,
                        rowWidth: wraps ? nil : rows.map { max(cardWidth, $0.contentWidth) },
                        bodyHeight: cards.bodyHeight(of: card.index),
                        wraps: wraps,
                        showsAllLines: showingAllLines.contains(file.id),
                        onShowAllLines: { showingAllLines.insert(file.id) },
                        palette: palette
                    )
                    .equatable()
                    .padding(.bottom, DeckDiffCards.spacing)
                }
                Color.clear.frame(height: cards.totalHeight - cards.tops[built.last.map { $0.index + 1 } ?? 0])
            }
            .padding(.horizontal, DeckDiffCards.spacing)
            .onGeometryChange(for: CGFloat.self, of: { max(0, $0.size.width - 2 * DeckDiffCards.spacing) }) { cardWidth = $0 }
            .onGeometryChange(for: CGFloat.self, of: { -$0.frame(in: .named(Self.scrollSpace)).minY }) { scrollTop in
                // Not observed: scrolling redraws the list only when something else has to be built.
                memory.scrollTop = scrollTop
                if cards.built(scrollTop: scrollTop, viewportHeight: viewportHeight) != built { scrolledOn &+= 1 }
            }
        }
        .coordinateSpace(name: Self.scrollSpace)
        .onGeometryChange(for: CGFloat.self, of: { DeckDiffRows.viewportBucket($0.size.height) }) { viewportHeight = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
            scrollBarHeight = Self.shownScrollBarHeight
        }
    }
}

/// A changed file: its header and, unless collapsed, its lines or what there is to say instead.
private struct DeckDiffFileCard: View, Equatable {
    let store: DeckStore
    let file: DeckParsedDiffFile
    let isCollapsed: Bool
    /// The file's lines; nil when it shows none.
    let rows: DeckDiffRows?
    let builtRows: Range<Int>
    /// The width of every line: the widest one's, and at least the card's. Nil when they wrap: one
    /// set here would keep the card from getting narrower with the panel.
    let rowWidth: CGFloat?
    /// The height below the header's line of all there is, built or not.
    let bodyHeight: CGFloat
    let wraps: Bool
    let showsAllLines: Bool
    let onShowAllLines: () -> Void
    let palette: DeckPalette

    @State private var hoveredHeader = false
    @State private var hoveredLineID: String?

    /// Scrolling and refreshes redraw only the cards that change. `rows` follows from the rest.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.file == rhs.file
            && lhs.isCollapsed == rhs.isCollapsed
            && lhs.builtRows == rhs.builtRows
            && lhs.rowWidth == rhs.rowWidth
            && lhs.bodyHeight == rhs.bodyHeight
            && lhs.wraps == rhs.wraps
            && lhs.showsAllLines == rhs.showsAllLines
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if !isCollapsed {
                Rectangle().fill(palette.border).frame(height: DeckDiffCards.ruleHeight)

                if let rows, wraps {
                    lines(rows)
                } else if let rows {
                    ScrollView(.horizontal, showsIndicators: true) {
                        lines(rows)
                    }
                    .frame(height: bodyHeight)
                } else {
                    note
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.border, lineWidth: 1))
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    store.toggleDiffFileExpanded(file.id)
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgTertiary)
                        .frame(width: 12)

                    Text(file.status)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(statusColor(file.status))
                        .frame(width: 14)

                    Text(file.fileName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)

                    if !file.directoryPath.isEmpty {
                        Text(file.directoryPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // The actions cover the line counts while hovered instead of replacing them: they are
            // taller, and swapping one for the other changed the header's height.
            DeckDiffStatPill(stat: file.stat, palette: palette, compact: true)
                .opacity(hoveredHeader ? 0 : 1)
                .overlay(alignment: .trailing) {
                    if hoveredHeader { headerActions }
                }
        }
        .padding(.horizontal, 10)
        .frame(height: DeckDiffCards.headerHeight)
        .background(palette.codeHeaderBg)
        .contentShape(Rectangle())
        .onHover { hoveredHeader = $0 }
    }

    private var headerActions: some View {
        HStack(spacing: 3) {
            DeckIconButton(systemImage: "at", palette: palette, size: 22, iconSize: 10, helpText: "引用此文件到输入框") {
                store.attachContextChip(path: file.path)
            }
            DeckIconButton(systemImage: "doc.text", palette: palette, size: 22, iconSize: 10, helpText: "预览完整文件") {
                store.inspectFileFromDiff(file.path)
            }
            DeckIconButton(systemImage: "doc.on.doc", palette: palette, size: 22, iconSize: 10, helpText: "复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
                store.showToast("已复制文件路径")
            }
        }
        .fixedSize()
        .background(palette.codeHeaderBg)
    }

    private func statusColor(_ status: String) -> Color {
        if status.contains("D") { return palette.red }
        if status.contains("A") || status.contains("?") { return palette.green }
        if status.contains("R") { return palette.accent }
        return palette.amber
    }

    // MARK: - A file without lines

    /// On one row at the panel's narrowest: the card's height is known before it is built.
    private var note: some View {
        HStack(spacing: 8) {
            Text(noteText)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgTertiary)
                .lineLimit(1)
            Spacer()
            if !file.isBinary {
                Button("查看文件") {
                    store.inspectFileFromDiff(file.path)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.accent)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: bodyHeight)
        .background(palette.codeBg)
    }

    private var noteText: String {
        if file.isBinary { return "二进制文件已变更" }
        if file.isUnread { return "改动太多，此文件未读取" }
        return file.status == "?" ? "未跟踪的新文件，暂无 Diff" : "暂无文本变更片段"
    }

    // MARK: - Lines

    /// The rows in view, between spaces as tall as the rows before and after them. No AppKit view
    /// per line: text selection is on the line under the pointer only.
    private func lines(_ rows: DeckDiffRows) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(width: rowWidth, height: rows.top(of: builtRows.lowerBound))
            ForEach(rows.items[builtRows]) { row in
                switch row.kind {
                case .hunkHeader(let header):
                    hunkHeaderRow(header)
                        .frame(width: rowWidth, height: row.height, alignment: .leading)
                        .background(palette.diffHunkBg)
                case .line(let line) where wraps:
                    // Should it take a row more than `DeckDiffWrap` says, it is still shown whole.
                    diffLineRow(line)
                        .frame(minHeight: row.height, alignment: .top)
                case .line(let line):
                    diffLineRow(line)
                        .frame(width: rowWidth, height: row.height, alignment: .leading)
                        .clipped()
                case .showRest(let count):
                    showRestButton(count)
                        .frame(width: rowWidth, height: row.height, alignment: .leading)
                }
            }
            Color.clear.frame(width: rowWidth, height: rows.totalHeight - rows.top(of: builtRows.upperBound))
        }
        .background(palette.codeBg)
    }

    private func hunkHeaderRow(_ header: String) -> some View {
        Text(header)
            .font(.system(size: 10.8, design: .monospaced))
            .foregroundStyle(palette.diffHunkFg)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func showRestButton(_ count: Int) -> some View {
        Button("显示剩余 \(count) 行…", action: onShowAllLines)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.accent)
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func diffLineRow(_ line: DeckParsedDiffLine) -> some View {
        let isHovered = hoveredLineID == line.id
        let rowBg: Color = {
            switch line.kind {
            case .addition: return palette.diffAddBg
            case .deletion: return palette.diffDelBg
            case .context, .note: return Color.clear
            }
        }()
        let gutterBg: Color = {
            switch line.kind {
            case .addition: return palette.diffAddGutter
            case .deletion: return palette.diffDelGutter
            case .context, .note: return Color.clear
            }
        }()
        let stripeColor: Color = {
            switch line.kind {
            case .addition: return palette.green
            case .deletion: return palette.red
            case .context, .note: return Color.clear
            }
        }()

        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(stripeColor)
                .frame(width: 2.5)

            // Dual Line Numbers (Old + New)
            HStack(spacing: 2) {
                lineNumber(line.oldLineNumber)
                lineNumber(line.newLineNumber)
            }
            .font(.system(size: 10.2, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(palette.fgTertiary.opacity(0.78))
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(gutterBg)

            // Sign (+ / - / space)
            Text(line.prefix)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(
                    line.kind == .addition ? palette.green
                        : (line.kind == .deletion ? palette.red : palette.fgTertiary)
                )
                .frame(width: 12, alignment: .center)
                .padding(.vertical, 2)

            // Line content
            Text(line.content.isEmpty ? " " : line.content)
                .font(.system(size: 11.2, design: .monospaced))
                .foregroundStyle(
                    line.kind == .note ? palette.fgTertiary : palette.fg
                )
                // Each selectable `Text` is backed by an AppKit view: only the line under the
                // pointer is selectable, as in the conversation.
                .deckSelectableText()
                .environment(\.deckTextSelectable, isHovered)
                .lineLimit(wraps ? nil : 1)
                .fixedSize(horizontal: !wraps, vertical: true)
                .padding(.trailing, 10)
                .padding(.vertical, 2)

            Spacer(minLength: 0)
                .background(rowBg)
                // Over the line, not beside it: the button is taller than a line of code.
                .overlay(alignment: .trailing) {
                    if isHovered, let ln = line.primaryLineNumber {
                        Button {
                            store.attachContextChip(path: file.path, lineRange: ln...ln)
                        } label: {
                            Image(systemName: "plus.bubble")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .deckHelp("引用此行 @\(file.fileName):L\(ln) 到输入框")
                    }
                }
        }
        .onHover { entering in
            hoveredLineID = entering ? line.id : (hoveredLineID == line.id ? nil : hoveredLineID)
        }
    }

    /// Always on one row: from 1000 up it is a little smaller. It used to read "16…", or to take two
    /// rows where lines wrap.
    private func lineNumber(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(width: 24, alignment: .trailing)
    }
}
