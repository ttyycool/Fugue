import AppKit
import SwiftUI

/// Editorial Markdown renderer matching T3 Code:
/// renders ATX headings, inline code pills & links, GFM tables, lists, blockquotes,
/// and syntax-highlighted fenced code blocks with one-click copy.
public struct DeckMarkdownView: View {
    public let markdown: String
    public let palette: DeckPalette

    public init(markdown: String, palette: DeckPalette) {
        self.markdown = markdown
        self.palette = palette
    }

    public var body: some View {
        let items = DeckMarkdownParser.parse(markdown)
        VStack(alignment: .leading, spacing: 11) {
            ForEach(items) { item in
                if let text = Self.imageText(of: item.block), !DeckInlineImages.candidates(in: text).isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        renderBlock(item.block, id: item.id)
                        // The images the block names, under it (a click enlarges them).
                        DeckInlineImageStrip(text: text, palette: palette)
                    }
                } else {
                    renderBlock(item.block, id: item.id)
                }
            }
        }
    }

    /// The text of a block that may name images; code blocks and tables are left as they are.
    static func imageText(of block: DeckMarkdownBlock) -> String? {
        switch block {
        case .heading(_, let text), .paragraph(let text), .blockquote(let text): return text
        case .bulletList(let items): return items.joined(separator: "\n")
        case .orderedList(let items): return items.map(\.text).joined(separator: "\n")
        case .codeBlock, .table, .divider: return nil
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: DeckMarkdownBlock, id: String) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text, fontSize: headingSize(level), weight: .semibold, color: palette.fg, key: id)
                .padding(.top, level <= 2 ? 4 : 1)

        case .paragraph(let text):
            inlineText(text, fontSize: 13.8, weight: .regular, color: palette.fg, key: id)
                .lineSpacing(4.5)

        case .codeBlock(let language, let code):
            DeckCodeBlockCard(language: language, code: code, palette: palette, selectionKey: id)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle()
                            .fill(palette.fgTertiary)
                            .frame(width: 4.5, height: 4.5)
                            .offset(y: -2)
                        inlineText(item, fontSize: 13.8, weight: .regular, color: palette.fg,
                                   key: "\(id).\(index)", kind: .listItem(list: id, marker: "-"))
                            .lineSpacing(4)
                    }
                }
            }
            .padding(.leading, 4)

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(item.number).")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgTertiary)
                            .monospacedDigit()
                            .frame(minWidth: 18, alignment: .trailing)
                        inlineText(item.text, fontSize: 13.8, weight: .regular, color: palette.fg,
                                   key: "\(id).\(index)", kind: .listItem(list: id, marker: "\(item.number)."))
                            .lineSpacing(4)
                    }
                }
            }
            .padding(.leading, 2)

        case .blockquote(let text):
            inlineText(text, fontSize: 13.5, weight: .regular, color: palette.fgSecondary, key: id)
                .lineSpacing(4)
                .padding(.leading, 12)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(palette.borderStrong)
                        .frame(width: 2.5)
                        .padding(.vertical, 2)
                }

        case .table(let headers, let rows):
            DeckMarkdownTableView(headers: headers, rows: rows, palette: palette, selectionKey: id)

        case .divider:
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 18
        case 2: return 15.5
        case 3: return 14.2
        default: return 13.5
        }
    }

    @ViewBuilder
    private func inlineText(
        _ raw: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color,
        key: String,
        kind: DeckMessageTextKind = .prose
    ) -> some View {
        let attributed = styledInlineAttributed(raw, fontSize: fontSize, weight: weight, color: color)
        DeckMessageText(text: Text(attributed), plain: String(attributed.characters), kind: kind, key: key)
            .fixedSize(horizontal: false, vertical: true)
            .deckLinkCursor(Self.linkLayout(raw, attributed, fontSize: fontSize, weight: weight))
    }

    private static let inlineCache = DeckRenderCache<AttributedString>(countLimit: 6000, costLimit: 32 * 1024 * 1024)
    /// Nil inside for a text without links, so it is not looked at again.
    private static let linkLayoutCache = DeckRenderCache<DeckLinkLayout?>(countLimit: 2000, costLimit: 16 * 1024 * 1024)

    private static func linkLayout(_ raw: String, _ attributed: AttributedString, fontSize: CGFloat, weight: Font.Weight) -> DeckLinkLayout? {
        let key = "\(fontSize)|\(weight.hashValue)|\(raw)"
        if let cached = linkLayoutCache.value(for: key) {
            return cached
        }
        let built = DeckLinkLayout(attributed, fontSize: fontSize, weight: weight == .semibold ? .semibold : .regular)
        linkLayoutCache.set(built, for: key, cost: built == nil ? 16 : raw.utf8.count * 8)
        return built
    }

    private func styledInlineAttributed(
        _ raw: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color
    ) -> AttributedString {
        // The style arguments are fixed per block kind and theme, so they name the variant.
        let variant = color == palette.fg ? "p" : "s"
        let key = "\(palette.isDark ? "d" : "l")\(variant)|\(fontSize)|\(weight.hashValue)|\(raw)"
        if let cached = Self.inlineCache.value(for: key) {
            return cached
        }
        let built = buildInlineAttributed(raw, fontSize: fontSize, weight: weight, color: color)
        Self.inlineCache.set(built, for: key, cost: raw.utf8.count * 4)
        return built
    }

    private func buildInlineAttributed(
        _ raw: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color
    ) -> AttributedString {
        guard var attributed = DeckInlineMarkdown.attributed(raw) else {
            var fallback = AttributedString(raw)
            fallback.font = .system(size: fontSize, weight: weight)
            fallback.foregroundColor = color
            return fallback
        }

        for run in attributed.runs {
            let range = run.range
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                attributed[range].font = .system(size: max(11.5, fontSize - 1.3), design: .monospaced)
                attributed[range].foregroundColor = palette.fg
                attributed[range].backgroundColor = palette.pillBg
            } else {
                var runFont = Font.system(size: fontSize, weight: intent.contains(.stronglyEmphasized) ? .semibold : weight)
                if intent.contains(.emphasized) {
                    runFont = runFont.italic()
                }
                attributed[range].font = runFont
                attributed[range].foregroundColor = run.link != nil ? palette.accent : color
            }
        }
        DeckMarkdownLinks.addLinks(to: &attributed, accent: palette.accent)
        return attributed
    }
}

/// Inline Markdown as Foundation parses it, with bold and strikethrough that touch Chinese text.
///
/// CommonMark closes `**` after a punctuation mark only before a space or more punctuation. That
/// is made for text with spaces between words: in "**为什么没查清。**代码里" the asterisks stayed
/// on screen. The web page (`inline` in palette.js) takes any pair, so the two differed.
enum DeckInlineMarkdown {
    /// Put between a delimiter and the punctuation inside it for the parse, and taken out after:
    /// neither a space nor punctuation to the parser. The last private-use code point; a text that
    /// has it is parsed as it is.
    private static let joint: Character = "\u{10FFFD}"

    static func attributed(_ raw: String) -> AttributedString? {
        let jointed = jointed(raw)
        guard var parsed = try? AttributedString(
            markdown: jointed ?? raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return nil }
        if jointed != nil {
            while let at = parsed.characters.firstIndex(of: joint) {
                parsed.removeSubrange(at..<parsed.characters.index(after: at))
            }
        }
        return parsed
    }

    /// `raw` with a joint inside each `**…**` or `~~…~~` the parser would refuse only for the
    /// punctuation at its edge, next to CJK text. Nil when there is none. Escapes and code spans
    /// are left alone.
    static func jointed(_ raw: String) -> String? {
        guard raw.contains("**") || raw.contains("~~"), !raw.contains(joint) else { return nil }
        let text = Array(raw)
        var opened: [Character: Int] = [:]
        var joints: [Int] = []
        var i = 0
        while i < text.count {
            let c = text[i]
            if c == "\\" {
                i += 2
                continue
            }
            var end = i + 1
            guard c == "`" || c == "*" || c == "~" else {
                i = end
                continue
            }
            while end < text.count, text[end] == c { end += 1 }
            if c == "`" {
                i = closingBackticks(text, from: end, count: end - i) ?? end
                continue
            }
            defer { i = end }
            guard end - i == 2 else { continue }
            if let open = opened[c], open < i, !text[i - 1].isWhitespace {
                opened[c] = nil
                let before = open >= 3 ? text[open - 3] : nil
                if refused(outside: before, inside: text[open]) { joints.append(open) }
                if refused(outside: end < text.count ? text[end] : nil, inside: text[i - 1]) { joints.append(i) }
            } else if end < text.count, !text[end].isWhitespace {
                opened[c] = end
            }
        }
        guard !joints.isEmpty else { return nil }
        var out = text
        for at in joints.sorted(by: >) { out.insert(joint, at: at) }
        return String(out)
    }

    /// The end of the code span whose opening run of `count` backticks ends at `from`.
    private static func closingBackticks(_ text: [Character], from: Int, count: Int) -> Int? {
        var i = from
        while i < text.count {
            guard text[i] == "`" else {
                i += 1
                continue
            }
            var end = i
            while end < text.count, text[end] == "`" { end += 1 }
            if end - i == count { return end }
            i = end
        }
        return nil
    }

    /// Whether the parser takes a delimiter between these two for literal text, where one of them
    /// is CJK (Latin text keeps CommonMark's rule).
    private static func refused(outside: Character?, inside: Character) -> Bool {
        guard let outside, isMark(inside), !outside.isWhitespace, !isMark(outside) else { return false }
        return isCJK(outside) || isCJK(inside)
    }

    private static func isMark(_ c: Character) -> Bool { c.isPunctuation || c.isSymbol }

    private static func isCJK(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x2018...0x201D, 0x2026, 0x2014: return true // “ ” ‘ ’ … — as Chinese text writes them
        case 0x1100...0x11FF, 0x2E80...0xA4CF, 0xAC00...0xD7FF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF,
             0x20000...0x3FFFF: return true
        default: return false
        }
    }
}

/// Clickable things in a reply that Markdown does not make links of: a file path in `code`
/// (`Sources/x.swift:42`) and a web address written out. They open in the inspector's Preview tab.
enum DeckMarkdownLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The link Deck puts on a file path: `deck-path:` and the path as written.
    static func pathURL(_ path: String) -> URL? {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return URL(string: "\(DeckPreviewTarget.pathLinkScheme):\(encoded)")
    }

    static func addLinks(to attributed: inout AttributedString, accent: Color) {
        var edits: [(Range<AttributedString.Index>, URL)] = []
        for run in attributed.runs where run.link == nil {
            let range = run.range
            let text = String(attributed[range].characters)
            if (run.inlinePresentationIntent ?? []).contains(.code) {
                if let url = DeckPreviewTarget.webURL(text) {
                    edits.append((range, url))
                } else if DeckPreviewTarget.looksLikePath(text), let url = pathURL(text) {
                    edits.append((range, url))
                }
                continue
            }
            guard let detector, text.contains("http") || text.contains("www.") else { continue }
            let ns = text as NSString
            for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let found = ns.substring(with: match.range)
                // Only what is written as an address: "README.md" is a domain to the detector.
                guard found.hasPrefix("http://") || found.hasPrefix("https://") || found.hasPrefix("www."),
                      let url = DeckPreviewTarget.webURL(found),
                      let textRange = Range(match.range, in: text) else { continue }
                let start = text.distance(from: text.startIndex, to: textRange.lowerBound)
                let length = text.distance(from: textRange.lowerBound, to: textRange.upperBound)
                let lower = attributed.characters.index(range.lowerBound, offsetBy: start)
                let upper = attributed.characters.index(lower, offsetBy: length)
                edits.append((lower..<upper, url))
            }
        }
        for (range, url) in edits {
            attributed[range].link = url
            attributed[range].foregroundColor = accent
        }
    }
}

// MARK: - Syntax Highlighting Helper

public enum DeckCodeHighlighter {
    private static let highlightCache = DeckRenderCache<AttributedString>(countLimit: 600, costLimit: 48 * 1024 * 1024)

    public static func highlight(_ code: String, language: String, palette: DeckPalette) -> AttributedString {
        let key = "\(palette.isDark ? "d" : "l")|\(language)|\(code)"
        if let cached = highlightCache.value(for: key) {
            return cached
        }
        let built = highlightUncached(code, language: language, palette: palette)
        highlightCache.set(built, for: key, cost: code.utf8.count * 6)
        return built
    }

    private static func highlightUncached(_ code: String, language: String, palette: DeckPalette) -> AttributedString {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result = AttributedString()
        for (idx, line) in lines.enumerated() {
            let spans = DeckCodeTokenizer.tokenizeLine(line, language: language)
            for span in spans {
                var part = AttributedString(span.text)
                part.foregroundColor = color(for: span.kind, palette: palette)
                result.append(part)
            }
            if idx + 1 < lines.count {
                result.append(AttributedString("\n"))
            }
        }
        return result
    }

    public static func highlightLine(_ line: String, language: String, palette: DeckPalette) -> AttributedString {
        let spans = DeckCodeTokenizer.tokenizeLine(line, language: language)
        var result = AttributedString()
        for span in spans {
            var part = AttributedString(span.text)
            part.foregroundColor = color(for: span.kind, palette: palette)
            result.append(part)
        }
        return result
    }

    private static func color(for kind: DeckSyntaxTokenKind, palette: DeckPalette) -> Color {
        switch kind {
        case .plain: return palette.fg
        case .keyword: return palette.syntaxKeyword
        case .typeOrAnnotation: return palette.syntaxType
        case .string: return palette.syntaxString
        case .number: return palette.syntaxNumber
        case .comment: return palette.syntaxComment
        case .addition: return palette.green
        case .deletion: return palette.red
        case .hunk: return palette.diffHunkFg
        }
    }
}

// MARK: - Fenced Code Block Card

private struct DeckCodeBlockCard: View {
    let language: String
    let code: String
    let palette: DeckPalette
    let selectionKey: String

    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5))
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copied ? palette.green : palette.fgSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.codeHeaderBg)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.border).frame(height: 1)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                DeckMessageText(
                    text: Text(DeckCodeHighlighter.highlight(code, language: language, palette: palette))
                        .font(.system(size: 12.2, design: .monospaced)),
                    plain: code,
                    kind: .code(language: language),
                    key: selectionKey
                )
                    .lineSpacing(3.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }
            .background(palette.codeBg)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(palette.border, lineWidth: 1)
        )
    }
}

// MARK: - Markdown Table

private struct DeckMarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let palette: DeckPalette
    let selectionKey: String

    private static let cellCache = DeckRenderCache<AttributedString>(countLimit: 4000, costLimit: 8 * 1024 * 1024)

    private static func cellAttributed(_ cell: String) -> AttributedString {
        if let cached = cellCache.value(for: cell) {
            return cached
        }
        let built = DeckInlineMarkdown.attributed(cell) ?? AttributedString(cell)
        cellCache.set(built, for: cell, cost: cell.utf8.count * 4)
        return built
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { idx, header in
                        DeckMessageText(
                            text: Text(header).font(.system(size: 12, weight: .semibold)),
                            plain: header,
                            kind: .tableCell(table: selectionKey, row: -1),
                            key: "\(selectionKey).h.\(idx)"
                        )
                            .foregroundStyle(palette.fg)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.codeHeaderBg)
                            .overlay(alignment: .trailing) {
                                if idx + 1 < headers.count {
                                    Rectangle().fill(palette.border).frame(width: 1)
                                }
                            }
                    }
                }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.borderStrong).frame(height: 1)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { cIdx, cell in
                            let attributed = Self.cellAttributed(cell)
                            DeckMessageText(
                                text: Text(attributed).font(.system(size: 12.2)),
                                plain: String(attributed.characters),
                                kind: .tableCell(table: selectionKey, row: rIdx),
                                key: "\(selectionKey).\(rIdx).\(cIdx)"
                            )
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(rIdx % 2 == 1 ? palette.cardBg.opacity(0.45) : palette.codeBg)
                                .overlay(alignment: .trailing) {
                                    if cIdx + 1 < row.count {
                                        Rectangle().fill(palette.border).frame(width: 1)
                                    }
                                }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if rIdx + 1 < rows.count {
                            Rectangle().fill(palette.border).frame(height: 1)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(palette.border, lineWidth: 1)
            )
        }
    }
}

/// Lets a row ask the conversation to keep it where it is on screen while it changes height
/// (text or a tool call expanded or collapsed), instead of following the bottom.
struct DeckRowPlacement: Equatable {
    let rowID: String
    let keep: (_ rowID: String, _ collapsing: Bool, _ fold: DeckFoldPlace?, _ opensAt: CGFloat?) -> Void

    /// Call before changing the row's height. `fold`: a collapse asked for from below what it
    /// folds (a "收起" under the text or steps it hides), with where those start and where the
    /// button is (`DeckFold`). When what folds starts above the viewport, the button and what
    /// follows it stay put; otherwise what is above the fold does. `opensAt`: where an opening
    /// starts, in points from the row's top (`DeckOpening`); what is below it moves down as it opens.
    func keepInPlace(collapsing: Bool, fold: DeckFoldPlace? = nil, opensAt: CGFloat? = nil) {
        keep(rowID, collapsing, fold, opensAt)
    }

    // The closure always reaches the same conversation; rows differ by id only.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.rowID == rhs.rowID }
}

/// Where a fold is in the conversation's viewport, in points below its top (negative: above it).
struct DeckFoldPlace: Equatable {
    /// The top of what the collapse hides.
    var top: CGFloat
    /// The top of the collapse button, under it.
    var end: CGFloat
}

/// Kept by an expanded part and its collapse button (`deckReportsFoldTop` / `deckReportsFoldEnd`)
/// and read when the button is clicked; not view state. Only expanded parts have one reporting,
/// so nothing measures while everything is folded.
final class DeckFold {
    var top: CGFloat?
    var end: CGFloat?

    var place: DeckFoldPlace? {
        guard let top, let end else { return nil }
        return DeckFoldPlace(top: top, end: end)
    }
}

/// Where a part opens in its conversation row: the bottom of the line that opens it, in points
/// from the row's top (`deckReportsOpening`). Kept by the line and read when it is clicked; not
/// view state. Row space moves only when the row is laid out again, never when it scrolls.
final class DeckOpening {
    var bottom: CGFloat?
}

extension View {
    /// The bottom of the line that opens a part, in its row (`DeckOpening`).
    func deckReportsOpening(_ opening: DeckOpening) -> some View {
        onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named(DeckMessageSelection.coordinateSpace)).maxY }) {
            opening.bottom = $0
        }
    }

    /// The top of what a collapse hides, in the innermost scroll view's viewport.
    func deckReportsFoldTop(_ fold: DeckFold) -> some View {
        onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .scrollView).minY }) { fold.top = $0 }
    }

    /// The top of the collapse button, in the innermost scroll view's viewport.
    func deckReportsFoldEnd(_ fold: DeckFold) -> some View {
        onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .scrollView).minY }) { fold.end = $0 }
    }
}

private struct DeckRowPlacementKey: EnvironmentKey {
    static let defaultValue: DeckRowPlacement? = nil
}

extension EnvironmentValues {
    var deckRowPlacement: DeckRowPlacement? {
        get { self[DeckRowPlacementKey.self] }
        set { self[DeckRowPlacementKey.self] = newValue }
    }
}

private struct DeckTextSelectableKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether `deckSelectableText()` makes text selectable here. The conversation turns it off
    /// for every row but the one under the pointer.
    var deckTextSelectable: Bool {
        get { self[DeckTextSelectableKey.self] }
        set { self[DeckTextSelectableKey.self] = newValue }
    }
}

extension View {
    /// `.textSelection(.enabled)` where `deckTextSelectable` allows it. Each selectable `Text` is
    /// backed by an AppKit overlay view, so long lists enable it only where the pointer is.
    func deckSelectableText() -> some View {
        modifier(DeckSelectableTextModifier())
    }
}

private struct DeckSelectableTextModifier: ViewModifier {
    @Environment(\.deckTextSelectable) private var selectable

    func body(content: Content) -> some View {
        if selectable {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// The text selected in the conversation. SwiftUI's text selection does not say what is
/// selected, so this asks the focused view to copy it, reads that, and puts the clipboard back
/// as it was.
@MainActor
enum DeckTextSelection {
    /// The selection, when it is a part of `message` (whitespace aside); nil otherwise: nothing
    /// selected, or a selection somewhere else (another message, the input).
    static func selectedText(within message: String) -> String? {
        let pasteboard = NSPasteboard.general
        let saved = (pasteboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        let before = pasteboard.changeCount
        guard NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil),
              pasteboard.changeCount != before else { return nil }
        let copied = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        if !saved.isEmpty { pasteboard.writeObjects(saved) }
        guard let copied, isPart(copied, of: message) else { return nil }
        return copied.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compared without whitespace: the rendered Markdown copies without its markup and with
    /// its own line breaks.
    static func isPart(_ excerpt: String, of message: String) -> Bool {
        func squeezed(_ s: String) -> String {
            String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
                .map(Character.init))
        }
        let part = squeezed(excerpt)
        guard part.count >= 2 else { return false }
        let whole = squeezed(message)
        if whole.contains(part) { return true }
        // Markdown markup (`**`, backticks, list markers) is not in the copied text.
        let markup = CharacterSet(charactersIn: "*_`#>|-")
        func plain(_ s: String) -> String {
            String(s.unicodeScalars.filter { !markup.contains($0) }.map(Character.init))
        }
        return plain(whole).contains(plain(part))
    }
}
