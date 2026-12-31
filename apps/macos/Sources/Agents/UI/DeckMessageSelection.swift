import AppKit
import SwiftUI

/// Text selection across the paragraphs and messages of a conversation.
///
/// SwiftUI's `.textSelection(.enabled)` selects inside one `Text` only, and a message is many of
/// them: one per paragraph, heading, list item, table cell and code block. A drag stopped at the
/// end of the paragraph it started in, and there was no way to copy two paragraphs, let alone two
/// messages, in one go. Each selectable `Text` was also an AppKit view, which is why only the row
/// under the pointer had them (the lazy stack live-locked updating them).
///
/// Here the message texts stay plain SwiftUI `Text`. Each one registers with this object:
/// its string, its frame in the conversation's document, and the layout SwiftUI drew it with (a
/// `TextRenderer` keeps it, and draws the selection's highlight under the glyphs). One AppKit
/// view behind all the rows, not in any row, follows the mouse, maps points to
/// characters through those layouts, and copies. Nothing AppKit lives in the rows.
@MainActor
final class DeckMessageSelection {
    /// The coordinate space of the conversation's document, shared by the text frames and the
    /// view that takes the mouse.
    static let coordinateSpace = "deck-message-selection"

    /// A place in the conversation's text: a character offset (UTF-16) in one registered text.
    struct Position: Equatable {
        let key: String
        let offset: Int
    }

    private(set) var entries: [String: DeckMessageTextEntry] = [:]
    /// Parts of the messages that are not their text (a cluster of tool calls, a command): their
    /// frames in the document, and whether they are built now. A drag that starts on one does not
    /// select the messages' text.
    var barriers: [String: (frame: CGRect, isLive: Bool)] {
        rawBarriers.mapValues { barrier in (frame: resolved(barrier.frame, row: barrier.row) ?? .null, isLive: barrier.isLive && isBuilt(barrier.row)) }
    }
    /// Barriers as their rows report them: frames in the row (`row`), or in the document.
    private var rawBarriers: [String: (frame: CGRect, isLive: Bool, row: String?)] = [:]

    /// Where a row of the conversation is in the document (its top left), built or not. The
    /// conversation's rows are hosted one by one: texts report frames in their row, placed by
    /// this. Nil (no rows) when texts report frames in the document itself.
    var rowOrigin: ((String) -> CGPoint?)?
    /// Whether a row is built now (its texts are on screen or near it).
    var rowIsBuilt: ((String) -> Bool)?
    /// A row's place among the rows, and the message it shows (part of). Asked when they are
    /// needed: rows come in above ones that stay as they are, and a message whose end was shown
    /// first gets its beginning, which is no reason to build those again. Nil: as the texts said
    /// when they registered.
    var rowOrder: ((String) -> Int?)?
    var rowMessage: ((String) -> String?)?

    fileprivate func resolved(_ frame: CGRect?, row: String?) -> CGRect? {
        guard let frame else { return nil }
        guard let row, let rowOrigin else { return frame }
        guard !frame.isNull, let origin = rowOrigin(row) else { return frame.isNull ? frame : nil }
        return frame.offsetBy(dx: origin.x, dy: origin.y)
    }

    fileprivate func isBuilt(_ row: String?) -> Bool {
        guard let row, let rowIsBuilt else { return true }
        return rowIsBuilt(row)
    }
    private(set) var anchor: Position?
    private(set) var focus: Position?
    /// The selection's view is the first responder: the highlight shows in the accent colour,
    /// otherwise grey, as AppKit's text views do.
    private(set) var isActive = true
    /// Reading order, rebuilt when an entry is added or moves.
    private var orderCache: [DeckMessageTextEntry]?
    /// Asked to update the I-beam areas when texts move.
    var onLayoutChanged: (() -> Void)?

    /// The entry for a text, created on first use. Its string and kind follow what is shown.
    func entry(key: String, order: Int, messageID: String, text: String, kind: DeckMessageTextKind, row: String? = nil) -> DeckMessageTextEntry {
        if let existing = entries[key] {
            if existing.order != order { existing.order = order; orderCache = nil }
            existing.row = row
            existing.messageID = messageID
            if existing.text != text { existing.text = text }
            existing.kind = kind
            return existing
        }
        let made = DeckMessageTextEntry(key: key, order: order, messageID: messageID, text: text, kind: kind)
        made.row = row
        made.owner = self
        entries[key] = made
        orderCache = nil
        return made
    }

    /// The rows are other ones, or in another order. A selection that starts or ends in a row
    /// that is gone goes with it.
    func rowsChanged() {
        orderCache = nil
        if let anchor, let focus, entries[anchor.key]?.frame == nil || entries[focus.key]?.frame == nil { clear() }
    }

    /// Another conversation: nothing of the last one stays selected or registered.
    func reset() {
        entries.removeAll()
        rawBarriers.removeAll()
        anchor = nil
        focus = nil
        orderCache = nil
    }

    func frameChanged(_ entry: DeckMessageTextEntry, to frame: CGRect) {
        guard entry.localFrame != frame else { return }
        entry.localFrame = frame
        orderCache = nil
        onLayoutChanged?()
    }

    func barrierChanged(key: String, frame: CGRect? = nil, live: Bool? = nil, row: String? = nil) {
        var barrier = rawBarriers[key] ?? (frame: .null, isLive: false, row: row)
        if let frame { barrier.frame = frame }
        if let live { barrier.isLive = live }
        if let row { barrier.row = row }
        rawBarriers[key] = barrier
    }

    func liveChanged(_ entry: DeckMessageTextEntry, live: Bool) {
        guard entry.reportedLive != live else { return }
        entry.reportedLive = live
        onLayoutChanged?()
    }

    /// Every text measured so far, in reading order: by row, then top to bottom, left to right
    /// within it. Rows scrolled away keep their entries, so a selection can run through them.
    var ordered: [DeckMessageTextEntry] {
        if let orderCache { return orderCache }
        let placed = entries.values.compactMap { entry in
            entry.frame.map { (entry: entry, order: entry.placeInOrder, frame: $0) }
        }
        let sorted = placed.sorted { a, b in
            if a.order != b.order { return a.order < b.order }
            if abs(a.frame.minY - b.frame.minY) > 0.5 { return a.frame.minY < b.frame.minY }
            if abs(a.frame.minX - b.frame.minX) > 0.5 { return a.frame.minX < b.frame.minX }
            return a.entry.key < b.entry.key
        }.map(\.entry)
        orderCache = sorted
        return sorted
    }

    /// The texts on screen now (built rows), with their frames.
    var liveEntries: [DeckMessageTextEntry] {
        ordered.filter(\.isLive)
    }

    // MARK: Points to characters

    /// The text and character under `point` (document coordinates). `strict`: only on a text
    /// (where a selection may start); otherwise the nearest place, as a drag extends to.
    func position(at point: CGPoint, strict: Bool) -> Position? {
        let live = liveEntries
        if let hit = live.first(where: { $0.frame!.insetBy(dx: -2, dy: -2).contains(point) }) {
            return Position(key: hit.key, offset: hit.characterOffset(at: point))
        }
        if strict { return nil }
        // Beside a text, on the height of one of its lines (a table's cells, a short line): the
        // nearest such text.
        let beside = live.filter { $0.frame!.minY <= point.y && point.y <= $0.frame!.maxY }
        if let nearest = beside.min(by: { horizontalDistance(point, $0.frame!) < horizontalDistance(point, $1.frame!) }) {
            return Position(key: nearest.key, offset: nearest.characterOffset(at: point))
        }
        // Between texts: the end of the last one above the point, or the start of the first.
        if let above = live.last(where: { $0.frame!.maxY < point.y }) {
            return Position(key: above.key, offset: above.length)
        }
        if let first = live.first {
            return Position(key: first.key, offset: 0)
        }
        return nil
    }

    /// Where a drag that starts at `point` begins. On a text, its character. In the blank space
    /// around the texts (beside a line, past its end, between paragraphs and messages, in a row's
    /// margins), the nearest place, as in a text view: the end of the line beside it, or of the
    /// text above. Nil on a part of a message that is not text (tool calls, a command, which keep
    /// their own selection), and where there is no text at all.
    func startPosition(at point: CGPoint) -> Position? {
        if let onText = position(at: point, strict: true) { return onText }
        let live = liveEntries
        guard !live.isEmpty else { return nil }
        let besideALine = live.contains { $0.frame!.minY <= point.y && point.y <= $0.frame!.maxY }
        // A barrier covers its whole height: beside a tool row is not beside a text.
        if !besideALine, barriers.values.contains(where: { $0.isLive && !$0.frame.isNull && $0.frame.minY <= point.y && point.y <= $0.frame.maxY }) {
            return nil
        }
        return position(at: point, strict: false)
    }

    private func horizontalDistance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        if point.x < rect.minX { return rect.minX - point.x }
        if point.x > rect.maxX { return point.x - rect.maxX }
        return 0
    }

    // MARK: Selecting

    func select(anchor: Position?, focus: Position?) {
        self.anchor = anchor
        self.focus = focus
        applyMarks()
    }

    func clear() {
        guard anchor != nil || focus != nil else { return }
        select(anchor: nil, focus: nil)
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        applyMarks()
    }

    /// The word at a position (double click).
    func selectWord(at position: Position) {
        guard let entry = entries[position.key], entry.length > 0 else { return }
        let index = min(position.offset, entry.length - 1)
        let range = NSAttributedString(string: entry.text).doubleClick(at: index)
        select(anchor: Position(key: entry.key, offset: range.location), focus: Position(key: entry.key, offset: NSMaxRange(range)))
    }

    /// The paragraph at a position (triple click): a whole paragraph, list item or cell, one line
    /// of a code block.
    func selectParagraph(at position: Position) {
        guard let entry = entries[position.key] else { return }
        let ns = entry.text as NSString
        var range = ns.paragraphRange(for: NSRange(location: min(position.offset, ns.length), length: 0))
        // Without the line break that ends it.
        while range.length > 0, let last = ns.substring(with: NSRange(location: NSMaxRange(range) - 1, length: 1)).unicodeScalars.first,
              CharacterSet.newlines.contains(last) {
            range.length -= 1
        }
        select(anchor: Position(key: entry.key, offset: range.location), focus: Position(key: entry.key, offset: NSMaxRange(range)))
    }

    /// Every text of the message the selection is in (Select All).
    func selectMessage() {
        guard let key = (focus ?? anchor)?.key, let message = entries[key]?.message else { return }
        let texts = ordered.filter { $0.message == message }
        guard let first = texts.first, let last = texts.last else { return }
        select(anchor: Position(key: first.key, offset: 0), focus: Position(key: last.key, offset: last.length))
    }

    /// Start and end, in reading order, with the indices of their texts in `ordered`.
    private func orderedEnds() -> (start: (Int, Int), end: (Int, Int))? {
        guard let anchor, let focus else { return nil }
        let list = ordered
        guard let a = list.firstIndex(where: { $0.key == anchor.key }),
              let f = list.firstIndex(where: { $0.key == focus.key }) else { return nil }
        let aOff = min(anchor.offset, list[a].length), fOff = min(focus.offset, list[f].length)
        if a < f || (a == f && aOff <= fOff) {
            return ((a, aOff), (f, fOff))
        }
        return ((f, fOff), (a, aOff))
    }

    /// What each text shows selected. Only texts whose part changes are written, so only they
    /// draw again.
    private func applyMarks() {
        var marks: [String: DeckSelectionMark] = [:]
        if let ends = orderedEnds(), ends.start != ends.end {
            let list = ordered
            for index in ends.start.0...ends.end.0 {
                let entry = list[index]
                let lo = index == ends.start.0 ? ends.start.1 : 0
                let hi = index == ends.end.0 ? ends.end.1 : entry.length
                if hi > lo {
                    marks[entry.key] = DeckSelectionMark(range: NSRange(location: lo, length: hi - lo), active: isActive)
                }
            }
        }
        for entry in entries.values {
            let mark = marks[entry.key]
            if entry.mark != mark { entry.mark = mark }
        }
    }

    var hasSelection: Bool {
        guard let ends = orderedEnds() else { return false }
        return ends.start != ends.end
    }

    /// The selected text, as it reads: paragraphs apart by a blank line, list items on lines of
    /// their own with their bullet or number, a table's cells by tabs and its rows by lines, a
    /// code block fenced when it is copied with text around it.
    func selectedText() -> String? {
        guard let ends = orderedEnds(), ends.start != ends.end else { return nil }
        let list = ordered
        let spansTexts = ends.start.0 != ends.end.0
        var out = ""
        var previous: DeckMessageTextEntry?
        for index in ends.start.0...ends.end.0 {
            let entry = list[index]
            let lo = index == ends.start.0 ? ends.start.1 : 0
            let hi = index == ends.end.0 ? ends.end.1 : entry.length
            guard hi > lo else { continue }
            var piece = (entry.text as NSString).substring(with: NSRange(location: lo, length: hi - lo))
            if spansTexts {
                switch entry.kind {
                case .listItem(_, let marker) where lo == 0:
                    piece = "\(marker) \(piece)"
                case .code(let language):
                    piece = "```\(language)\n\(piece)\(piece.hasSuffix("\n") ? "" : "\n")```"
                case .quote:
                    piece = piece.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
                default:
                    break
                }
            }
            if let previous {
                out += Self.separator(between: previous, and: entry)
            }
            out += piece
            previous = entry
        }
        return out.isEmpty ? nil : out
    }

    private static func separator(between a: DeckMessageTextEntry, and b: DeckMessageTextEntry) -> String {
        guard a.message == b.message else { return "\n\n" }
        switch (a.kind, b.kind) {
        case (.listItem(let x, _), .listItem(let y, _)) where x == y:
            return "\n"
        case (.tableCell(let x, let rowA), .tableCell(let y, let rowB)) where x == y:
            return rowA == rowB ? "\t" : "\n"
        default:
            return "\n\n"
        }
    }

    // MARK: Pasteboard

    @discardableResult
    func copyToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let text = selectedText() else { return false }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return true
    }
}

/// What a text is, for copying it with the rest of a selection.
enum DeckMessageTextKind: Equatable {
    case prose
    /// `marker`: "-" or "3.", as the list shows it.
    case listItem(list: String, marker: String)
    case code(language: String)
    case tableCell(table: String, row: Int)
    /// A quoted passage (a quote card of a sent prompt): copied with text around it as a
    /// Markdown block quote.
    case quote
}

struct DeckSelectionMark: Equatable {
    var range: NSRange
    var active: Bool
}

/// One selectable text of the conversation. Only `mark` is observed: the text's view reads it,
/// so a selection change redraws just the texts it touches.
@MainActor
@Observable
final class DeckMessageTextEntry {
    @ObservationIgnored let key: String
    @ObservationIgnored var order: Int
    @ObservationIgnored var messageID: String
    @ObservationIgnored var text: String {
        didSet {
            length = (text as NSString).length
            layout.setText(text)
        }
    }
    @ObservationIgnored private(set) var length: Int
    @ObservationIgnored var kind: DeckMessageTextKind
    /// As the text reported it: in its row when `row` is set, otherwise in the document; nil
    /// until it is first laid out.
    @ObservationIgnored var localFrame: CGRect?
    /// The conversation row the text is in (rows are hosted one by one).
    @ObservationIgnored var row: String?
    @ObservationIgnored weak var owner: DeckMessageSelection?
    /// Shown, as the text reported it (appeared, not disappeared).
    @ObservationIgnored var reportedLive = false

    /// In the conversation's document; nil until it is first laid out.
    var frame: CGRect? {
        get { owner?.resolved(localFrame, row: row) ?? (owner == nil ? localFrame : nil) }
        set { localFrame = newValue }
    }

    /// Its row's place among the rows, and the message the row is part of, as they are now.
    var placeInOrder: Int { row.flatMap { owner?.rowOrder?($0) } ?? order }
    var message: String { row.flatMap { owner?.rowMessage?($0) } ?? messageID }

    /// Built now: shown, and its row is built.
    var isLive: Bool {
        get { reportedLive && (owner?.isBuilt(row) ?? true) }
        set { reportedLive = newValue }
    }
    @ObservationIgnored let layout = DeckTextLayoutBox()

    var mark: DeckSelectionMark?

    init(key: String, order: Int, messageID: String, text: String, kind: DeckMessageTextKind) {
        self.key = key
        self.order = order
        self.messageID = messageID
        self.text = text
        self.length = (text as NSString).length
        self.kind = kind
        layout.setText(text)
    }

    /// The character offset nearest to `point` (document coordinates).
    func characterOffset(at point: CGPoint) -> Int {
        guard let frame else { return 0 }
        let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        if local.y < 0 { return 0 }
        if local.y > frame.height { return length }
        return layout.characterOffset(at: local) ?? (local.x < frame.width / 2 ? 0 : length)
    }
}

/// The layout SwiftUI drew a text with, kept by its renderer for finding characters, and where
/// the text's paragraphs start: the layout counts characters from the start of each paragraph.
final class DeckTextLayoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Any?
    private var starts: [Int] = [0]
    private var textLength = 0
    private var composed: NSString = ""

    @available(macOS 15.0, *)
    var layout: Text.Layout? {
        get { lock.withLock { stored as? Text.Layout } }
        set { lock.withLock { stored = newValue } }
    }

    func setText(_ text: String) {
        let ns = text as NSString
        var found: [Int] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
            found.append(range.location)
        }
        if found.isEmpty { found = [0] }
        // A text ending in a line break has an empty last paragraph, which has a line too.
        if ns.length > 0, let last = ns.substring(from: ns.length - 1).unicodeScalars.first, CharacterSet.newlines.contains(last) {
            found.append(ns.length)
        }
        lock.withLock {
            starts = found
            textLength = ns.length
            composed = ns
        }
    }

    /// Paragraph starts, the text's length, the text.
    var text: (starts: [Int], length: Int, string: NSString) {
        lock.withLock { (starts, textLength, composed) }
    }

    func characterOffset(at point: CGPoint) -> Int? {
        guard #available(macOS 15.0, *), let layout else { return nil }
        let text = self.text
        return DeckTextLayoutGeometry.characterOffset(at: point, in: layout, paragraphStarts: text.starts, length: text.length, text: text.string)
    }
}

@available(macOS 15.0, *)
enum DeckTextLayoutGeometry {
    /// `Text.Layout.CharacterIndex` keeps its value to itself; it is one `Int` (`@frozen`).
    static func offset(_ index: Text.Layout.CharacterIndex) -> Int {
        withUnsafeBytes(of: index) { $0.load(as: Int.self) }
    }

    struct Glyph {
        let minX: CGFloat
        let maxX: CGFloat
        /// Offsets in the whole text.
        let lowest: Int
        let highest: Int
    }

    struct LaidLine {
        let glyphs: [Glyph]
        /// Where the line's paragraph starts in the text.
        let paragraphStart: Int
        let originX: CGFloat
        let top: CGFloat
        let bottom: CGFloat
    }

    /// The layout's lines with offsets in the whole text. A paragraph's character indices start
    /// at 0, and an empty paragraph is a line without glyphs.
    static func lines(of layout: Text.Layout, paragraphStarts: [Int]) -> [LaidLine] {
        let rects = layout.map { $0.typographicBounds.rect }
        var result: [LaidLine] = []
        var paragraph = 0
        var started = false
        var lastHighest = -1
        for (i, line) in layout.enumerated() {
            var raw: [(minX: CGFloat, maxX: CGFloat, lo: Int, hi: Int)] = []
            for run in line {
                for index in run.indices {
                    let slice = run[index]
                    let indices = slice.characterIndices.map(offset)
                    guard let lo = indices.min(), let hi = indices.max() else { continue }
                    let bounds = slice.typographicBounds
                    raw.append((bounds.origin.x, bounds.origin.x + bounds.width, lo, hi))
                }
            }
            if raw.isEmpty {
                if started { paragraph += 1 }
                started = true
                lastHighest = Int.max
            } else {
                let lowest = raw.map(\.lo).min() ?? 0
                if started && lowest <= lastHighest { paragraph += 1 }
                started = true
                lastHighest = raw.map(\.hi).max() ?? 0
            }
            let base = paragraphStarts[min(paragraph, paragraphStarts.count - 1)]
            let glyphs = raw.map { Glyph(minX: $0.minX, maxX: $0.maxX, lowest: base + $0.lo, highest: base + $0.hi) }
                .sorted { $0.minX < $1.minX }
            // Bands that touch: the gap between two lines is shared out between them.
            let top = i == 0 ? rects[i].minY : (rects[i - 1].maxY + rects[i].minY) / 2
            let bottom = i == rects.count - 1 ? rects[i].maxY + line.typographicBounds.leading : (rects[i].maxY + rects[i + 1].minY) / 2
            result.append(LaidLine(glyphs: glyphs, paragraphStart: base, originX: rects[i].minX, top: top, bottom: bottom))
        }
        return result
    }

    static func characterOffset(at point: CGPoint, in layout: Text.Layout, paragraphStarts: [Int], length: Int, text: NSString) -> Int? {
        let lines = lines(of: layout, paragraphStarts: paragraphStarts)
        guard !lines.isEmpty else { return nil }
        let line = lines.first { point.y < $0.bottom } ?? lines[lines.count - 1]
        // An empty paragraph: its start.
        guard !line.glyphs.isEmpty else { return min(line.paragraphStart, length) }
        for glyph in line.glyphs where point.x < (glyph.minX + glyph.maxX) / 2 {
            return min(glyph.lowest, length)
        }
        // Past the line's last glyph: after its last character (a wrapped line's trailing space
        // included, so the next line starts after it).
        let last = line.glyphs.map(\.highest).max() ?? 0
        guard last < length else { return length }
        return min(NSMaxRange(text.rangeOfComposedCharacterSequence(at: last)), length)
    }

    /// The rectangles to fill under the characters of `range`, a band per line.
    static func selectionRects(for range: NSRange, in layout: Text.Layout, paragraphStarts: [Int]) -> [CGRect] {
        var rects: [CGRect] = []
        for line in lines(of: layout, paragraphStarts: paragraphStarts) {
            if line.glyphs.isEmpty {
                // An empty line inside the selection shows a sliver, as AppKit's text views do.
                if NSLocationInRange(line.paragraphStart, range) {
                    rects.append(CGRect(x: line.originX, y: line.top, width: 4, height: line.bottom - line.top))
                }
                continue
            }
            let selected = line.glyphs.filter { $0.highest >= range.location && $0.lowest < NSMaxRange(range) }
            guard let minX = selected.map(\.minX).min(), let maxX = selected.map(\.maxX).max() else { continue }
            rects.append(CGRect(x: minX, y: line.top, width: maxX - minX, height: line.bottom - line.top))
        }
        return rects
    }
}

/// Draws a text as SwiftUI would, with the selected part's highlight under it, and keeps the
/// layout for hit testing.
@available(macOS 15.0, *)
struct DeckSelectionTextRenderer: TextRenderer, Equatable {
    let box: DeckTextLayoutBox
    let mark: DeckSelectionMark?

    func draw(layout: Text.Layout, in ctx: inout GraphicsContext) {
        box.layout = layout
        if let mark, mark.range.length > 0 {
            let color = Color(nsColor: mark.active ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor)
            for rect in DeckTextLayoutGeometry.selectionRects(for: mark.range, in: layout, paragraphStarts: box.text.starts) {
                ctx.fill(Path(rect), with: .color(color))
            }
        }
        for line in layout {
            ctx.draw(line)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.box === rhs.box && lhs.mark == rhs.mark
    }
}

/// Where a text sits in the conversation, so it can register with the selection: the
/// conversation's selection, the row's place in reading order, and a key unique in the
/// conversation and the same each time the text is built.
struct DeckMessageSelectionScope: Equatable {
    let selection: DeckMessageSelection
    let order: Int
    let messageID: String
    let path: String
    /// The conversation row the texts are in: their frames are reported in it.
    let row: String

    init(selection: DeckMessageSelection, order: Int, messageID: String, path: String, row: String? = nil) {
        self.selection = selection
        self.order = order
        self.messageID = messageID
        self.path = path
        self.row = row ?? path
    }

    func appending(_ component: String) -> DeckMessageSelectionScope {
        DeckMessageSelectionScope(selection: selection, order: order, messageID: messageID, path: "\(path)|\(component)", row: row)
    }

    func key(_ local: String) -> String { "\(path)|\(local)" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection === rhs.selection && lhs.order == rhs.order && lhs.messageID == rhs.messageID && lhs.path == rhs.path && lhs.row == rhs.row
    }
}

private struct DeckMessageSelectionScopeKey: EnvironmentKey {
    static let defaultValue: DeckMessageSelectionScope? = nil
}

extension EnvironmentValues {
    /// Set by the conversation for each row: its texts select across paragraphs and messages.
    /// Elsewhere (the preview pane) nil, and texts select one at a time as before.
    var deckMessageSelectionScope: DeckMessageSelectionScope? {
        get { self[DeckMessageSelectionScopeKey.self] }
        set { self[DeckMessageSelectionScopeKey.self] = newValue }
    }
}

extension View {
    /// Adds a component to the selection keys of the texts inside (a segment, a thought).
    func deckMessageSelectionPath(_ scope: DeckMessageSelectionScope?, _ component: String) -> some View {
        environment(\.deckMessageSelectionScope, scope?.appending(component))
    }

    /// Marks a part of a message that is not its text (tool calls, a command): a drag that
    /// starts on it, or beside it, does not start the conversation's selection.
    func deckMessageSelectionBarrier(_ key: String) -> some View {
        modifier(DeckMessageSelectionBarrier(key: key))
    }
}

private struct DeckMessageSelectionBarrier: ViewModifier {
    let key: String
    @Environment(\.deckMessageSelectionScope) private var scope

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *), let scope {
            let selection = scope.selection
            let key = scope.key("barrier.\(self.key)")
            let row = scope.row
            content
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(DeckMessageSelection.coordinateSpace))
                } action: { frame in
                    selection.barrierChanged(key: key, frame: frame, row: row)
                }
                .onAppear { selection.barrierChanged(key: key, live: true, row: row) }
                .onDisappear { selection.barrierChanged(key: key, live: false, row: row) }
        } else {
            content
        }
    }
}

/// A message text that takes part in the conversation's selection: a `Text`, registered under
/// `key`, drawn with the selection's highlight. Outside a conversation, or before macOS 15, a
/// text selectable on its own as before.
struct DeckMessageText: View {
    let text: Text
    let plain: String
    let kind: DeckMessageTextKind
    let key: String

    @Environment(\.deckMessageSelectionScope) private var scope

    var body: some View {
        if #available(macOS 15.0, *), let scope {
            DeckRegisteredMessageText(text: text, plain: plain, kind: kind, key: scope.key(key), scope: scope)
        } else {
            text.deckSelectableText()
        }
    }
}

@available(macOS 15.0, *)
private struct DeckRegisteredMessageText: View {
    let text: Text
    let plain: String
    let kind: DeckMessageTextKind
    let key: String
    let scope: DeckMessageSelectionScope

    var body: some View {
        let selection = scope.selection
        let entry = selection.entry(key: key, order: scope.order, messageID: scope.messageID, text: plain, kind: kind, row: scope.row)
        text
            .textRenderer(DeckSelectionTextRenderer(box: entry.layout, mark: entry.mark))
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(DeckMessageSelection.coordinateSpace))
            } action: { frame in
                selection.frameChanged(entry, to: frame)
            }
            .onAppear { selection.liveChanged(entry, live: true) }
            .onDisappear { selection.liveChanged(entry, live: false) }
    }
}

// MARK: - The view that takes the mouse

/// Sits behind the conversation's rows, the size of its document, in the selection's
/// coordinate space. It is never hit (SwiftUI keeps every click): it watches the window's mouse
/// events, selects, and is the first responder that copies.
struct DeckMessageSelectionHost: NSViewRepresentable {
    let selection: DeckMessageSelection

    func makeNSView(context: Context) -> DeckMessageSelectionHostView {
        let view = DeckMessageSelectionHostView()
        view.selection = selection
        return view
    }

    func updateNSView(_ nsView: DeckMessageSelectionHostView, context: Context) {
        nsView.selection = selection
    }

    static func dismantleNSView(_ nsView: DeckMessageSelectionHostView, coordinator: ()) {
        nsView.stopMonitoring()
    }
}

final class DeckMessageSelectionHostView: NSView, NSMenuItemValidation {
    var selection: DeckMessageSelection? {
        didSet {
            guard selection !== oldValue else { return }
            selection?.onLayoutChanged = { [weak self] in self?.scheduleCursorUpdate() }
        }
    }

    private var monitor: Any?
    /// A drag that started on a text is selecting.
    private var tracking = false
    /// A press in the blank space around the texts: where a selection starts if the mouse
    /// moves on (a click there selects nothing, and buttons in that space keep their clicks).
    private var pendingStart: (position: DeckMessageSelection.Position, location: NSPoint)?
    /// How far the mouse moves from a press beside the texts before it selects.
    static let blankDragThreshold: CGFloat = 3
    /// A click off the texts clears the selection once the click is handled (a button that
    /// acts on the selection, 引用, still sees it).
    private var clearAfterClick = false
    private var autoscrollTimer: Timer?
    private var lastDragLocation: NSPoint?
    private var cursorUpdateScheduled = false
    private var liveScrolling = false

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        stopAutoscroll()
    }

    override func becomeFirstResponder() -> Bool {
        selection?.setActive(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        selection?.setActive(false)
        return true
    }

    /// The part of the conversation on screen, in this view's coordinates.
    private var visibleArea: NSRect? {
        guard let scrollView = enclosingScrollView else { return nil }
        let clip = scrollView.contentView
        return convert(clip.bounds, from: clip)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let selection, let window, event.window === window else { return event }
        // A right-click or control-click on a link opens the link's menu (`DeckLinkContextMenu`).
        if DeckLinkClick.isContextClick(event.type, modifiers: event.modifierFlags), DeckLinkHover.link(for: event) != nil {
            return event
        }
        let point = convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDown:
            clearAfterClick = false
            pendingStart = nil
            guard let visible = visibleArea, visible.contains(point), conversationIsHit(by: event) else { return event }
            if event.modifierFlags.contains(.shift), selection.anchor != nil,
               let position = selection.position(at: point, strict: false) {
                selection.select(anchor: selection.anchor, focus: position)
                tracking = true
                return event
            }
            guard let position = selection.position(at: point, strict: true) else {
                if selection.hasSelection { clearAfterClick = true }
                // Beside the texts: a drag from here selects from the nearest character.
                if surfaceIsHit(by: event), let start = selection.startPosition(at: point) {
                    pendingStart = (start, event.locationInWindow)
                }
                return event
            }
            switch event.clickCount {
            case 2: selection.selectWord(at: position)
            case 3...: selection.selectParagraph(at: position)
            default: selection.select(anchor: position, focus: position)
            }
            tracking = true
            lastDragLocation = event.locationInWindow
        case .leftMouseDragged:
            if !tracking, let pending = pendingStart {
                let moved = hypot(event.locationInWindow.x - pending.location.x, event.locationInWindow.y - pending.location.y)
                guard moved >= Self.blankDragThreshold else { return event }
                pendingStart = nil
                clearAfterClick = false
                selection.select(anchor: pending.position, focus: pending.position)
                tracking = true
            }
            guard tracking else { return event }
            lastDragLocation = event.locationInWindow
            extendSelection(toWindowPoint: event.locationInWindow)
            updateAutoscroll()
        case .leftMouseUp:
            pendingStart = nil
            if tracking {
                tracking = false
                stopAutoscroll()
                if selection.hasSelection {
                    // After the click is handled: the view under the pointer takes the focus as
                    // it is dispatched.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let window = self.window, window.firstResponder !== self else { return }
                        window.makeFirstResponder(self)
                    }
                }
            } else if clearAfterClick {
                clearAfterClick = false
                // Twice later: after the click's own action (a button reading the selection).
                DispatchQueue.main.async {
                    DispatchQueue.main.async { [weak self] in self?.selection?.clear() }
                }
            }
        case .rightMouseDown:
            guard selection.hasSelection, let visible = visibleArea, visible.contains(point), conversationIsHit(by: event),
                  let position = selection.position(at: point, strict: true),
                  let mark = selection.entries[position.key]?.mark,
                  NSLocationInRange(position.offset, mark.range) || position.offset == NSMaxRange(mark.range) else { return event }
            let menu = NSMenu()
            let item = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
            item.target = self
            menu.addItem(item)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return nil
        default:
            break
        }
        return event
    }

    /// The click lands on the conversation, not on something drawn over it (the image lightbox,
    /// the command palette): the window's own hit test reaches the conversation's scroll view.
    private func conversationIsHit(by event: NSEvent) -> Bool {
        guard let scrollView = enclosingScrollView, let content = window?.contentView else { return false }
        // `hitTest` takes a point in the view's superview.
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(point) else { return false }
        return hit === scrollView || hit.isDescendant(of: scrollView)
    }

    /// The press is on the conversation's own surface, not on an AppKit view in it (the scroll
    /// bar, a selectable text of its own) nor on something drawn over it.
    private func surfaceIsHit(by event: NSEvent) -> Bool {
        guard let scrollView = enclosingScrollView, let content = window?.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        // SwiftUI draws the rows in containers of its own; an AppKit view among them that takes
        // the keyboard is a control or a text of its own.
        var view = content.hitTest(point)
        while let current = view, current !== scrollView {
            if current is NSScroller || current.acceptsFirstResponder { return false }
            view = current.superview
        }
        return view === scrollView
    }

    private func extendSelection(toWindowPoint location: NSPoint) {
        guard let selection, let anchor = selection.anchor else { return }
        var point = convert(location, from: nil)
        if let visible = visibleArea {
            point.y = min(max(point.y, visible.minY + 1), visible.maxY - 1)
        }
        if let position = selection.position(at: point, strict: false) {
            selection.select(anchor: anchor, focus: position)
        }
    }

    // MARK: Scrolling while dragging past the edge

    private func updateAutoscroll() {
        guard let location = lastDragLocation, let visible = visibleArea else { return }
        let point = convert(location, from: nil)
        let outside = point.y < visible.minY || point.y > visible.maxY
        if outside, autoscrollTimer == nil {
            startLiveScroll()
            autoscrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.autoscrollStep() }
            }
        } else if !outside {
            stopAutoscroll()
        }
    }

    private func autoscrollStep() {
        guard tracking, let location = lastDragLocation, let scrollView = enclosingScrollView, let visible = visibleArea else {
            stopAutoscroll()
            return
        }
        let point = convert(location, from: nil)
        let distance = point.y < visible.minY ? point.y - visible.minY : (point.y > visible.maxY ? point.y - visible.maxY : 0)
        guard distance != 0 else { stopAutoscroll(); return }
        let step = max(-60, min(60, distance / 2))
        let clip = scrollView.contentView
        var origin = clip.bounds.origin
        let documentHeight = scrollView.documentView?.bounds.height ?? 0
        let maxY = max(0, documentHeight - clip.bounds.height)
        // The document is flipped in SwiftUI's scroll view (down = larger y).
        let flipped = scrollView.documentView?.isFlipped ?? true
        origin.y = min(max(0, origin.y + (flipped ? step : -step)), maxY)
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
        extendSelection(toWindowPoint: location)
    }

    private func startLiveScroll() {
        guard !liveScrolling, let scrollView = enclosingScrollView else { return }
        liveScrolling = true
        // The conversation then stops following the bottom, as for a scroll by hand.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
    }

    private func stopAutoscroll() {
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
        if liveScrolling, let scrollView = enclosingScrollView {
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        }
        liveScrolling = false
    }

    // MARK: Copy

    @objc func copy(_ sender: Any?) {
        selection?.copyToPasteboard()
    }

    override func selectAll(_ sender: Any?) {
        selection?.selectMessage()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return selection?.hasSelection ?? false }
        if menuItem.action == #selector(selectAll(_:)) { return selection?.anchor != nil }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "c":
            guard selection?.hasSelection == true else { return false }
            copy(nil)
            return true
        case "a":
            guard selection?.anchor != nil else { return false }
            selectAll(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    // MARK: The I-beam over the texts

    private func scheduleCursorUpdate() {
        guard !cursorUpdateScheduled else { return }
        cursorUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cursorUpdateScheduled = false
            self.window?.invalidateCursorRects(for: self)
        }
    }

    override func resetCursorRects() {
        guard let selection else { return }
        // AppKit keeps only the parts on screen.
        for entry in selection.liveEntries {
            guard let frame = entry.frame, !frame.isEmpty else { continue }
            addCursorRect(frame, cursor: .iBeam)
        }
    }
}
