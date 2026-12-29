import AppKit

/// A file's diff in the inspector as rows of known height: hunk headers, lines and "显示剩余 N 行"
/// buttons. The body's height and where each row sits are known without building any row, so the
/// inspector builds only the rows in view.
struct DeckDiffRows {
    /// The heights the rows had when they sized themselves (one line of 11.2 pt monospaced text
    /// with 2 pt above and below; a hunk header; the button).
    static let lineHeight: CGFloat = 18
    /// What each further row of a line that wraps adds to it.
    static let wrappedRowHeight: CGFloat = 14
    static let hunkHeaderHeight: CGFloat = 22
    static let showRestHeight: CGFloat = 26
    /// Lines of a hunk shown before "显示剩余 N 行".
    static let linesShownPerHunk = 240
    /// Built beyond each edge of the view, in points.
    static let overscan: CGFloat = 480
    /// The built rows move in steps of this many, so scrolling rebuilds only now and then.
    static let step = 32
    /// The view's height as the list takes it: rounded up to steps of this many points. Each new
    /// value rebuilt every line in view; resizing the window changed it on every frame and cost
    /// ~15 ms a frame (2026-12-08).
    static let viewportStep: CGFloat = 256

    /// `height` rounded up to a `viewportStep`: rows a little past the view's end are built too.
    static func viewportBucket(_ height: CGFloat) -> CGFloat {
        guard height > 0 else { return viewportStep }
        return (height / viewportStep).rounded(.up) * viewportStep
    }

    struct Item: Identifiable {
        enum Kind {
            case hunkHeader(String)
            case line(DeckParsedDiffLine)
            case showRest(Int)
        }

        let id: String
        let kind: Kind
        let height: CGFloat
    }

    let items: [Item]
    /// The top of each row, and the body's height last.
    let tops: [CGFloat]
    /// The widest row's width: the horizontal scroll reaches every line's end whichever rows are
    /// built. 0 when lines wrap.
    let contentWidth: CGFloat

    var totalHeight: CGFloat { tops.last ?? 0 }

    func top(of index: Int) -> CGFloat {
        tops[min(max(index, 0), tops.count - 1)]
    }

    /// - Parameter wrap: the width lines wrap at; nil: each stays on one row.
    init(file: DeckParsedDiffFile, showAllLines: Bool, wrap: DeckDiffWrap? = nil) {
        var items: [Item] = []
        for hunk in file.hunks {
            items.append(Item(id: "header-\(hunk.id)", kind: .hunkHeader(hunk.header), height: Self.hunkHeaderHeight))
            for line in Self.shownLines(of: hunk, showAllLines: showAllLines) {
                items.append(Item(id: line.id, kind: .line(line), height: wrap?.height(of: line.content) ?? Self.lineHeight))
            }
            if !showAllLines && hunk.lines.count > Self.linesShownPerHunk {
                items.append(Item(id: "rest-\(hunk.id)", kind: .showRest(hunk.lines.count - Self.linesShownPerHunk), height: Self.showRestHeight))
            }
        }
        var tops: [CGFloat] = [0]
        tops.reserveCapacity(items.count + 1)
        for item in items { tops.append(tops[tops.count - 1] + item.height) }
        self.items = items
        self.tops = tops
        self.contentWidth = wrap == nil ? Self.contentWidth(of: file, showAllLines: showAllLines) : 0
    }

    private static func shownLines(of hunk: DeckParsedDiffHunk, showAllLines: Bool) -> ArraySlice<DeckParsedDiffLine> {
        showAllLines ? hunk.lines[...] : hunk.lines.prefix(linesShownPerHunk)
    }

    /// `totalHeight` of a file's rows without making them: the list needs every file's.
    static func totalHeight(of file: DeckParsedDiffFile, showAllLines: Bool, wrap: DeckDiffWrap? = nil) -> CGFloat {
        file.hunks.reduce(0) { height, hunk in
            let shown = shownLines(of: hunk, showAllLines: showAllLines)
            let lines = wrap.map { wrap in shown.reduce(0) { $0 + wrap.height(of: $1.content) } } ?? CGFloat(shown.count) * lineHeight
            return height + hunkHeaderHeight + lines + (shown.count < hunk.lines.count ? showRestHeight : 0)
        }
    }

    /// `contentWidth` of a file's rows without making them.
    static func contentWidth(of file: DeckParsedDiffFile, showAllLines: Bool) -> CGFloat {
        var widest: CGFloat = 0
        for hunk in file.hunks {
            for line in shownLines(of: hunk, showAllLines: showAllLines) { widest = max(widest, estimatedWidth(of: line.content)) }
        }
        return (lineInset + widest + 10).rounded(.up)
    }

    /// The rows to build for a body whose top is `bodyTop` points below the top of a view
    /// `viewportHeight` points high (negative once scrolled past): those in view and `overscan`
    /// either side, in steps of `step` rows.
    func window(bodyTop: CGFloat, viewportHeight: CGFloat) -> Range<Int> {
        let from = -bodyTop - Self.overscan
        let to = -bodyTop + viewportHeight + Self.overscan
        guard !items.isEmpty, to > 0, from < totalHeight else { return 0..<0 }
        let first = (row(at: from) / Self.step) * Self.step
        let last = min(items.count, ((row(at: to) / Self.step) + 1) * Self.step)
        return first..<max(first, last)
    }

    /// The row at `y` points from the body's top, clamped to the rows.
    private func row(at y: CGFloat) -> Int {
        var low = 0, high = items.count - 1
        guard high >= 0 else { return 0 }
        if y <= 0 { return 0 }
        while low < high {
            let mid = (low + high + 1) / 2
            if tops[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    // MARK: - Widths

    /// What a line has beside its text: stripe 2.5, line numbers 4 + 24 + 2 + 24 + 4, sign 12, and
    /// 10 after the text.
    static let lineInset: CGFloat = 82.5
    static let font = NSFont.monospacedSystemFont(ofSize: 11.2, weight: .regular)
    private static let advance = ("0" as NSString).size(withAttributes: [.font: font]).width
    /// Tab stops, as SwiftUI lays text out.
    private static let tabWidth: CGFloat = 28

    /// A line's width in the diff's font, never short: wide characters count as two columns and
    /// emoji as two and a half, a little more than they take.
    static func estimatedWidth(of text: String) -> CGFloat {
        var x: CGFloat = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09:
                x = ((x / tabWidth).rounded(.down) + 1) * tabWidth
            case 0..<0x1100:
                x += advance
            default:
                x += advance * (scalar.properties.isEmojiPresentation ? 2.5 : 2)
            }
        }
        return x
    }
}

/// How tall lines are when they wrap at one width. `NSString` breaks a line where SwiftUI does; Core
/// Text's typesetter, though four times as fast, now and then takes a row less, and the list would
/// jump by it. Remembered: a long line takes 30–50 µs.
final class DeckDiffWrap {
    /// The width a line's text has.
    let width: CGFloat
    private var heights: [String: CGFloat] = [:]

    init(width: CGFloat) {
        self.width = width
    }

    func height(of text: String) -> CGFloat {
        guard width > 0, DeckDiffRows.estimatedWidth(of: text) > width else { return DeckDiffRows.lineHeight }
        if let known = heights[text] { return known }
        let rows = max(1, (Self.drawnHeight(of: text, width: width) / Self.drawnRowHeight).rounded())
        let height = DeckDiffRows.lineHeight + (rows - 1) * DeckDiffRows.wrappedRowHeight
        // An agent at work changes lines for hours.
        if heights.count > 2 * DeckDiffCards.maxWrappedLines { heights.removeAll() }
        heights[text] = height
        return height
    }

    /// Every row is as tall as any other, whatever the script. SwiftUI makes them a point taller.
    private static let drawnRowHeight = drawnHeight(of: "0", width: 100)

    private static func drawnHeight(of text: String, width: CGFloat) -> CGFloat {
        (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: DeckDiffRows.font]
        ).height
    }
}
