import AppKit

/// The Changes list laid out from its files alone: where each file's card is and how tall. The
/// list is as tall as all of them, and builds only the cards in view and their lines in view.
///
/// Every card used to be built. SwiftUI ends the app once too many views exist: a folder with 7476
/// changed files froze Agents for half a minute and then aborted it (2026-12-22). A lazy stack is
/// no way out: it guesses the height of the files it has not laid out, and a working tree mixes
/// long diffs with untracked files of one row, so the scroll bar's thumb was still far from the
/// bottom when the last file showed.
final class DeckDiffCards {
    /// The heights a card's parts had when they sized themselves: its header, the line under it,
    /// and what a file without lines says instead.
    static let headerHeight: CGFloat = 31
    static let ruleHeight: CGFloat = 1
    static let noteHeight: CGFloat = 34
    static let binaryNoteHeight: CGFloat = 38
    /// Between the cards, and around the list.
    static let spacing: CGFloat = 10
    /// Changes of more lines than this do not wrap: how tall each long line gets is worked out again
    /// for every width, ~0.1 s for this many, while the panel is dragged wider.
    static let maxWrappedLines = 10_000

    static func canWrap(_ files: [DeckParsedDiffFile]) -> Bool {
        var lines = 0
        for file in files {
            for hunk in file.hunks { lines += hunk.lines.count }
            if lines > maxWrappedLines { return false }
        }
        return true
    }

    /// What the layout follows from.
    struct Input: Equatable {
        var files: [DeckParsedDiffFile] = []
        var collapsed: Set<String> = []
        /// The files whose long hunks show every line ("显示剩余 N 行").
        var showingAllLines: Set<String> = []
        /// The width lines wrap in, and what scrolls sideways when it is wider; 0 until known.
        var width: CGFloat = 0
        var wraps = false
        /// What a scroll bar that is always there takes below the lines it scrolls; 0 for one that
        /// floats over them.
        var scrollBarHeight: CGFloat = 0
    }

    /// A card that is built, with the rows built of it (`DeckDiffRows.window`).
    struct Built: Equatable, Identifiable {
        /// The file's.
        let id: String
        let index: Int
        let rows: Range<Int>
    }

    private let input: Input
    /// The top of each card, and the list's height last.
    let tops: [CGFloat]
    private let wrap: DeckDiffWrap?
    /// Of each file: its height below the header's line, and how wide its lines are where that
    /// decides whether there is a scroll bar below them.
    private let bodyHeights: [CGFloat]
    private let contentWidths: [CGFloat]?
    private var rowsByCard: [Int: DeckDiffRows] = [:]

    var totalHeight: CGFloat { tops[tops.count - 1] }

    /// - Parameter last: the layout before this one, for what is the same in both.
    init(_ input: Input, after last: DeckDiffCards? = nil) {
        self.input = input
        let textWidth = input.width - DeckDiffRows.lineInset
        let wrap = !input.wraps ? nil : last?.wrap?.width == textWidth ? last?.wrap : DeckDiffWrap(width: textWidth)
        self.wrap = wrap

        // What follows from a file's lines is worked out again only for the files that changed:
        // collapsing one changes none of it, and neither does the panel's width unless lines wrap.
        let last = last?.wrap === wrap && last?.input.showingAllLines == input.showingAllLines ? last : nil
        let kept = Set(zip(input.files, last?.input.files ?? []).enumerated().lazy.filter { $1.0 == $1.1 }.map(\.offset))
        bodyHeights = input.files.enumerated().map { card, file in
            if let last, kept.contains(card) { return last.bodyHeights[card] }
            if file.isBinary { return Self.binaryNoteHeight }
            if file.hunks.isEmpty { return Self.noteHeight }
            return DeckDiffRows.totalHeight(of: file, showAllLines: input.showingAllLines.contains(file.id), wrap: wrap)
        }
        contentWidths = input.wraps || input.scrollBarHeight == 0 ? nil : input.files.enumerated().map { card, file in
            if let widths = last?.contentWidths, kept.contains(card) { return widths[card] }
            return DeckDiffRows.contentWidth(of: file, showAllLines: input.showingAllLines.contains(file.id))
        }
        rowsByCard = last?.rowsByCard.filter { kept.contains($0.key) } ?? [:]

        var tops = [Self.spacing]
        tops.reserveCapacity(input.files.count + 1)
        for (card, file) in input.files.enumerated() {
            var height = Self.headerHeight
            if !input.collapsed.contains(file.id) {
                height += Self.ruleHeight + bodyHeights[card]
                if let contentWidths, contentWidths[card] > input.width { height += input.scrollBarHeight }
            }
            tops.append(tops[card] + height + Self.spacing)
        }
        self.tops = tops
    }

    func follows(_ input: Input) -> Bool {
        self.input == input
    }

    /// A card's height below its header's line, with the scroll bar.
    func bodyHeight(of card: Int) -> CGFloat {
        tops[card + 1] - tops[card] - Self.spacing - Self.headerHeight - Self.ruleHeight
    }

    /// The rows of a card; nil when it shows none.
    func rows(of card: Int) -> DeckDiffRows? {
        let file = input.files[card]
        guard !file.isBinary, !file.hunks.isEmpty, !input.collapsed.contains(file.id) else { return nil }
        if let known = rowsByCard[card] { return known }
        let rows = DeckDiffRows(file: file, showAllLines: input.showingAllLines.contains(file.id), wrap: wrap)
        rowsByCard[card] = rows
        return rows
    }

    /// What to build for a view `viewportHeight` points high whose top is `scrollTop` points into
    /// the list: the cards in view and some either side. Past the list's end (it just became
    /// shorter) it is what the end shows.
    func built(scrollTop: CGFloat, viewportHeight: CGFloat) -> [Built] {
        guard !input.files.isEmpty else { return [] }
        let top = min(max(scrollTop, 0), max(0, totalHeight - viewportHeight))
        let first = card(at: top - DeckDiffRows.overscan)
        let last = card(at: top + viewportHeight + DeckDiffRows.overscan)
        // Scrolling through thousands of files would keep the rows of each.
        if rowsByCard.count > 100 { rowsByCard = rowsByCard.filter { (first...last).contains($0.key) } }
        return (first...last).map { card in
            let bodyTop = tops[card] + Self.headerHeight + Self.ruleHeight - top
            return Built(
                id: input.files[card].id,
                index: card,
                rows: rows(of: card)?.window(bodyTop: bodyTop, viewportHeight: viewportHeight) ?? 0..<0
            )
        }
    }

    /// The card at `y` points from the list's top, clamped to the cards.
    private func card(at y: CGFloat) -> Int {
        var low = 0, high = input.files.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if tops[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }
}
