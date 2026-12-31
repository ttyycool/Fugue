import SwiftUI

/// A quote at the top of a sent prompt's bubble, drawn as the composer's quote card was (accent
/// bar, who wrote it, the passage muted, the same fill, border and corners), without the remove
/// button. A long passage shows its first lines, with 展开 for the rest.
struct DeckSentQuoteCard: View {
    let quote: DeckSentQuote
    let palette: DeckPalette
    /// The selection key of the passage, when it is shown whole.
    let selectionKey: String

    @State private var expanded: Bool

    init(quote: DeckSentQuote, palette: DeckPalette, selectionKey: String, startsExpanded: Bool = false) {
        self.quote = quote
        self.palette = palette
        self.selectionKey = selectionKey
        _expanded = State(initialValue: startsExpanded)
    }

    static let collapsedLines = 3

    /// The first lines with text in them, as the composer's card shows them.
    private var leadingLines: [String] {
        quote.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// More than the collapsed card shows: more lines, or lines long enough to wrap past it.
    private var isLong: Bool {
        let lines = leadingLines
        return lines.count > Self.collapsedLines || lines.prefix(Self.collapsedLines).reduce(0) { $0 + $1.count } > 150
    }

    var body: some View {
        let long = isLong
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1)
                .fill(palette.accent.opacity(0.7))
                .frame(width: 2.5)
            VStack(alignment: .leading, spacing: 2) {
                Text(quote.cardHeading)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if expanded {
                    DeckMessageText(text: Text(quote.text).font(.system(size: 11.5)), plain: quote.text, kind: .quote, key: selectionKey)
                        .foregroundStyle(palette.fgSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(leadingLines.prefix(Self.collapsedLines).joined(separator: "\n"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgSecondary)
                        .lineSpacing(2)
                        .lineLimit(Self.collapsedLines)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if long {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text(expanded ? "收起" : "展开全部")
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgTertiary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                    .deckHelp(expanded ? "收起引用" : "展开整段引用")
                }
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
    }
}

/// A sent prompt's bubble with quotes: the quote cards over the message, as wide as the widest
/// of them. A card is as wide as its passage needs (its ideal width, up to the bubble's) and
/// then takes the column's width, so a short quote over a long message, or the reverse, lines up
/// at both edges, and a short quote over a short message keeps the bubble small.
struct DeckSentPromptColumn: Layout {
    var spacing: CGFloat = 8

    struct Stretches: LayoutValueKey {
        static let defaultValue = false
    }

    private func width(of subview: LayoutSubview, within available: CGFloat?) -> CGFloat {
        if subview[Stretches.self] {
            let ideal = subview.sizeThatFits(.unspecified).width
            return available.map { min(ideal, $0) } ?? ideal
        }
        return subview.sizeThatFits(ProposedViewSize(width: available, height: nil)).width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let column = subviews.map { width(of: $0, within: proposal.width) }.max() ?? 0
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }
        return CGSize(width: column, height: heights.reduce(0, +) + spacing * CGFloat(max(0, subviews.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let size = ProposedViewSize(width: bounds.width, height: nil)
            let height = subview.sizeThatFits(size).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: size)
            y += height + spacing
        }
    }
}
