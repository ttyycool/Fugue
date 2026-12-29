import Foundation

/// The input box of a coding agent as a terminal screen shows it: what the user typed and not
/// yet sent, and whether the cursor is at its end. Claude Code and Codex draw it between two
/// rules, Cursor CLI as a bar on a background of its own.
///
/// Read from the screen with its styles (fugue-server's `block.format` as `vt`): the agents draw
/// their placeholder ("Try …", "Ask Codex to do anything", "Plan, search, build anything") and
/// suggestions faint, the typed text plain, and show where typing goes (the terminal's cursor;
/// Cursor CLI's own reverse-video cell). Plain text cannot tell the two apart.
struct DeckTerminalInputBox: Equatable {
    /// The typed text, soft-wrapped rows joined again. A line break and a wrap are told apart by
    /// how the agents wrap (at a space when the next word does not fit, inside a word only when
    /// the row is full), so a rare line break where a wrap would also fall reads as a space.
    let text: String
    /// The cursor is after the last typed character: deleting backwards empties the box.
    let cursorAtEnd: Bool
    /// The box holds something the screen does not spell out (a paste or image shown as a
    /// "[Pasted text #1 …]" or "[Image #1]" token, or more rows than Cursor CLI's bar shows):
    /// its text is not the input.
    let hasTokens: Bool
    /// The screen shows where the cursor is. Cursor CLI draws its cursor only while its terminal
    /// has focus: without it, `cursorAtEnd` is known only for an empty box.
    var cursorShown = true
    /// Claude Code shows an entry of its prompt history, recalled with ↑ ("─── History 2/2 ───"
    /// on the box's top rule), not something typed or taken back from its queue. Read only by
    /// `parse(vt:acceptingHistory:)` with `acceptingHistory`.
    var recalledHistory = false

    /// Rows the box may span before it is not taken for one.
    static let maxRows = 24
    /// Rows of text Cursor CLI's bar shows at most (2026.12.04, any terminal size); a longer
    /// input scrolls inside it, with nothing on screen telling so.
    static let cursorBarRows = 6

    /// The input box in `vt`, or nil when none shows (a dialog, a menu, the agent not running, an
    /// agent drawing it otherwise).
    ///
    /// `acceptingHistory`: also a Claude Code box showing an entry of its prompt history, whose
    /// top rule carries a title ("─── History 2/2 ───"), marked `recalledHistory`. Without it such
    /// a box is not read (nil), as before Deck edited queued prompts: the readers of the box that
    /// keep it empty for a send see it as no box.
    ///
    /// `antigravity`: agy's box, a `>` row between two rules (read only for a model switch,
    /// `terminalSettingsInputTarget`).
    static func parse(vt: String, acceptingHistory: Bool = false, antigravity: Bool = false) -> DeckTerminalInputBox? {
        if antigravity {
            return parsedAntigravity.value(for: vt) {
                let screen = DeckVTScreen(vt: vt)
                let plain = screen.rows.indices.map { screen.text(row: $0, includeFaint: true) }.joined(separator: "\n")
                if DeckAgentInterstitial.detect(plain) != nil { return nil }
                return parseRuledBox(screen, acceptingHistory: false, openers: [">"])
            }
        }
        // The sync reads the screen every 0.7 s; an agent waiting for input shows the same one.
        if acceptingHistory {
            return parsedWithHistory.value(for: vt) { parseScreen(vt: vt, acceptingHistory: true) }
        }
        return parsed.value(for: vt) { parseScreen(vt: vt, acceptingHistory: false) }
    }

    private static let parsed = DeckRecentResults<DeckTerminalInputBox?>()
    private static let parsedWithHistory = DeckRecentResults<DeckTerminalInputBox?>()
    private static let parsedAntigravity = DeckRecentResults<DeckTerminalInputBox?>()

    private static func parseScreen(vt: String, acceptingHistory: Bool) -> DeckTerminalInputBox? {
        let screen = DeckVTScreen(vt: vt)
        // A trust / hooks / update screen has no input: its highlighted option ("❯ No, exit") is
        // not typed text, and Backspace or a paste there would go to the dialog.
        let plain = screen.rows.indices.map { screen.text(row: $0, includeFaint: true) }.joined(separator: "\n")
        if DeckAgentInterstitial.detect(plain) != nil { return nil }
        return parseRuledBox(screen, acceptingHistory: acceptingHistory) ?? parseCursorBar(screen)
    }

    /// Claude Code's and Codex's box: ❯ (Claude Code) or › (Codex) at the left edge under a rule,
    /// the text after it, another rule below. The rules span the terminal's width.
    private static func parseRuledBox(_ screen: DeckVTScreen, acceptingHistory: Bool,
                                      openers: Set<Character> = ["❯", "›"]) -> DeckTerminalInputBox? {
        let rows = screen.rows
        func plain(_ row: Int) -> String { screen.text(row: row, includeFaint: true) }
        func isRule(_ row: Int) -> Bool {
            guard rows.indices.contains(row) else { return false }
            let t = plain(row).trimmingCharacters(in: .whitespaces)
            return t.count >= 10 && t.allSatisfy { $0 == "─" }
        }
        // Claude Code's box showing a history entry: "─── History 2/2 ────…".
        func isHistoryRule(_ row: Int) -> Bool {
            guard acceptingHistory, rows.indices.contains(row) else { return false }
            let t = plain(row).trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("───"), t.hasSuffix("───") else { return false }
            let title = t.trimmingCharacters(in: CharacterSet(charactersIn: "─ "))
            return title.range(of: #"^History \d+/\d+$"#, options: .regularExpression) != nil
        }
        // The last row that opens a box: ❯ (Claude Code) or › (Codex) at the left edge, under a rule.
        guard let top = rows.indices.reversed().first(where: { row in
            guard isRule(row - 1) || isHistoryRule(row - 1), let first = screen.cell(row: row, column: 0) else { return false }
            guard openers.contains(first.character) else { return false }
            let second = screen.cell(row: row, column: 1)?.character
            return second == nil || second == " " || second == "\u{00A0}"
        }) else { return nil }
        guard let bottom = ((top + 1)..<min(rows.count, top + 1 + maxRows)).first(where: isRule) else { return nil }
        let boxRows = Array(top..<bottom)
        // Rows after the first are indented under the text.
        for row in boxRows.dropFirst() {
            for column in 0..<2 {
                if let c = screen.cell(row: row, column: column), c.character != " ", c.character != "\u{00A0}" { return nil }
            }
        }
        guard let cursor = screen.cursor, boxRows.contains(cursor.row) else { return nil }

        let width = max(10, DeckVTScreen.width(of: plain(top - 1).trimmingCharacters(in: .whitespaces)) - 2)
        var lines: [Line] = []
        for row in boxRows {
            var text = ""
            var last = 1
            for column in 2..<max(2, screen.columnCount(row: row)) {
                guard let c = screen.cell(row: row, column: column) else {
                    text.append(" ")
                    continue
                }
                if c.isContinuation { continue }
                // Faint is the placeholder and suggestions; grey after the cursor is a command's
                // argument hint (Claude Code's `/btw  [question]`): typed text is never after
                // the cursor in a colour of its own.
                if c.faint || (c.grey && Self.isAfter(row: row, column: column, cursor: cursor)) {
                    text.append(" ")
                    continue
                }
                text.append(c.character == "\u{00A0}" ? " " : c.character)
                if c.character != " " { last = column + DeckVTScreen.width(of: c.character) - 1 }
            }
            while text.last == " " { text.removeLast() }
            lines.append(Line(text: text, width: DeckVTScreen.width(of: text), lastColumn: last))
        }
        while lines.count > 1, lines.last?.text.isEmpty == true { lines.removeLast() }
        let joined = join(lines, width: width)

        // The cursor is at the end when nothing typed follows it.
        let lastTextRow = boxRows.indices.last(where: { $0 < lines.count && !lines[$0].text.isEmpty }).map { boxRows[$0] } ?? top
        let endColumn = lines.isEmpty ? 1 : lines[lastTextRow - top].lastColumn
        // Rows below the last text are line breaks typed at the end.
        let cursorAtEnd = cursor.row > lastTextRow || (cursor.row == lastTextRow && cursor.column > endColumn)
        return DeckTerminalInputBox(text: joined, cursorAtEnd: cursorAtEnd, hasTokens: containsToken(joined),
                                    recalledHistory: isHistoryRule(top - 1))
    }

    /// Cursor CLI's prompt bar (2026.12.04): rows on a background of their own (a dark grey on a
    /// dark terminal, a light one on a light terminal), a row of it above and below the text,
    /// spanning the width but a column at each side. "→ " opens the first row, faint while the
    /// input is empty; the text follows it and wraps under it, two columns short of the bar's
    /// end. Cursor hides the terminal's cursor and draws its own as a reverse-video cell, only
    /// while the terminal has focus. Its "[Pasted text #1 +30 lines]" token is faint, as are the
    /// placeholder, the "ctrl+c to stop" beside it and the ghost text of a suggestion.
    private static func parseCursorBar(_ screen: DeckVTScreen) -> DeckTerminalInputBox? {
        let rows = screen.rows
        func onBar(_ row: Int, _ column: Int) -> Bool { screen.cell(row: row, column: column)?.background == true }
        // The last row with the "→" on the bar, a column in; the menus below the bar (slash
        // commands, models) mark their pick with an arrow off the bar.
        var found: (row: Int, marker: Int)?
        for row in rows.indices.reversed() where row > 0 {
            for marker in 1...3 {
                guard let c = screen.cell(row: row, column: marker), c.character == "→", c.background,
                      onBar(row, marker - 1), onBar(row - 1, marker - 1),
                      screen.cell(row: row, column: marker + 1)?.character == " " else { continue }
                found = (row, marker)
                break
            }
            if found != nil { break }
        }
        guard let (top, marker) = found else { return nil }
        let barStart = marker - 1
        let textStart = marker + 2
        var below = top
        while below + 1 < rows.count, onBar(below + 1, barStart), below + 1 - top <= maxRows { below += 1 }
        // The bar's last row is its padding; one row of text has it right below.
        let boxRows = Array(top..<max(top + 1, below))
        for row in boxRows.dropFirst() {
            for column in marker..<textStart {
                if let c = screen.cell(row: row, column: column), c.character != " " { return nil }
            }
        }
        guard let barEnd = (0..<screen.columnCount(row: top - 1)).last(where: { onBar(top - 1, $0) }) else { return nil }
        let width = max(10, barEnd - 1 - textStart)

        var cursor: (row: Int, column: Int)?
        for row in boxRows {
            for column in textStart..<max(textStart, screen.columnCount(row: row)) where screen.cell(row: row, column: column)?.inverse == true {
                cursor = (row, column)
                break
            }
            if cursor != nil { break }
        }

        // Empty: the marker and the placeholder after it are faint. A placeholder that asks for
        // an answer ("Waiting for decision (y/n/p)...", "Answer questions (Enter to select/next,
        // Esc to skip)", "Approve mode switch (y/n)") is a question, not the input: a key typed
        // there answers it.
        if screen.cell(row: top, column: marker)?.faint == true {
            let placeholder = screen.text(row: top, includeFaint: true)
            if placeholder.contains("(y/n") || placeholder.contains("Enter to") || placeholder.contains("Esc to") { return nil }
            return DeckTerminalInputBox(text: "", cursorAtEnd: true, hasTokens: false, cursorShown: cursor != nil)
        }

        var lines: [Line] = []
        for row in boxRows {
            var text = ""
            var last = textStart - 1
            var faintRun: [(column: Int, character: Character)] = []
            func endFaintRun() {
                // A faint run is a token ("[Pasted text #1 +30 lines]", "[Image #1]") or not
                // typed (ghost text, "ctrl+c to stop").
                let run = String(faintRun.map(\.character))
                if containsToken(run) {
                    text += run
                    if let end = faintRun.last(where: { $0.character != " " }) {
                        last = end.column + DeckVTScreen.width(of: end.character) - 1
                    }
                } else {
                    text += String(repeating: " ", count: DeckVTScreen.width(of: run))
                }
                faintRun = []
            }
            for column in textStart..<max(textStart, min(screen.columnCount(row: row), barEnd)) {
                guard let c = screen.cell(row: row, column: column) else {
                    endFaintRun()
                    text.append(" ")
                    continue
                }
                if c.isContinuation { continue }
                if c.faint && !c.inverse {
                    faintRun.append((column, c.character))
                    continue
                }
                endFaintRun()
                text.append(c.character == "\u{00A0}" ? " " : c.character)
                if c.character != " " { last = column + DeckVTScreen.width(of: c.character) - 1 }
            }
            endFaintRun()
            while text.last == " " { text.removeLast() }
            lines.append(Line(text: text, width: DeckVTScreen.width(of: text), lastColumn: last))
        }
        while lines.count > 1, lines.last?.text.isEmpty == true { lines.removeLast() }
        let joined = join(lines, width: width)

        let cursorAtEnd: Bool
        if let cursor {
            let lastTextRow = lines.indices.last(where: { !lines[$0].text.isEmpty }).map { boxRows[$0] } ?? top
            let endColumn = lines.isEmpty ? textStart - 1 : lines[lastTextRow - top].lastColumn
            cursorAtEnd = cursor.row > lastTextRow || (cursor.row == lastTextRow && cursor.column > endColumn)
        } else {
            cursorAtEnd = joined.isEmpty
        }
        // A full bar may be the end of a longer input scrolled inside it.
        let clipped = boxRows.count >= cursorBarRows
        return DeckTerminalInputBox(text: joined, cursorAtEnd: cursorAtEnd, hasTokens: clipped || containsToken(joined),
                                    cursorShown: cursor != nil)
    }

    /// One row of a box: its text without trailing spaces, the columns it takes, and the column
    /// of its last character.
    private struct Line {
        var text: String
        var width: Int
        var lastColumn: Int
    }

    /// Rows joined again: a row the agent wrapped continues the one above (with the space it
    /// wrapped at), a row that did not need wrapping follows a line break.
    private static func join(_ lines: [Line], width: Int) -> String {
        var joined = lines.first?.text ?? ""
        for index in lines.indices.dropFirst() {
            let previous = lines[index - 1]
            let line = lines[index].text
            let firstWord = line.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            if previous.width >= width {
                joined += line
            } else if previous.width >= width - 3, let first = line.first, DeckVTScreen.width(of: first) == 2 {
                // A wide character that did not fit at the row's end (CJK wraps anywhere; Claude
                // Code's rows end a column or two before the rule's): no space between them.
                joined += line
            } else if !firstWord.isEmpty, previous.width + 1 + DeckVTScreen.width(of: firstWord) > width {
                joined += " " + line
            } else {
                joined += "\n" + line
            }
        }
        return joined
    }

    private static func containsToken(_ text: String) -> Bool {
        text.range(of: #"\[(Pasted text|Pasted Content|Image) #?\d*"#, options: .regularExpression) != nil
    }

    /// The parts of `text` the screen spells out, between its tokens ("[Pasted text #1 +11
    /// lines]", "[Image #1]"), each as `normalized`; empty ones left out.
    static func spelledOutParts(_ text: String) -> [String] {
        text.replacingOccurrences(of: #"\[(Pasted text|Pasted Content|Image) #?\d*[^\]]*\]"#, with: "\u{0}", options: .regularExpression)
            .split(separator: "\u{0}")
            .map { normalized(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func isAfter(row: Int, column: Int, cursor: (row: Int, column: Int)) -> Bool {
        row > cursor.row || (row == cursor.row && column >= cursor.column)
    }

    /// Text compared the way the screen can show it: runs of white space, line breaks included,
    /// as one space.
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// A terminal screen rebuilt from the VT bytes fugue-server formats it as: characters, whether
/// each is faint, and the cursor. Only what that format uses is read: SGR, cursor forward and the
/// closing cursor position.
struct DeckVTScreen {
    struct Cell: Equatable {
        var character: Character
        var faint: Bool
        /// The right half of a wide character.
        var isContinuation = false
        var bold = false
        /// Drawn in a grey: how Claude Code draws what is not typed beside what is (a command's
        /// argument hint, `[question]` after `/btw `), without the faint attribute.
        var grey = false
        /// Drawn in reverse video: Cursor CLI's own cursor.
        var inverse = false
        /// On a background colour of its own: Cursor CLI's prompt bar.
        var background = false
    }

    private(set) var rows: [[Cell?]] = []
    private(set) var cursor: (row: Int, column: Int)?

    init(vt: String) {
        var row = 0
        var column = 0
        var faint = false
        var bold = false
        var grey = false
        var inverse = false
        var background = false
        let chars = Array(vt)
        var i = 0
        func put(_ c: Character) {
            while rows.count <= row { rows.append([]) }
            let w = Self.width(of: c)
            while rows[row].count < column + w { rows[row].append(nil) }
            rows[row][column] = Cell(character: c, faint: faint, bold: bold, grey: grey, inverse: inverse, background: background)
            if w == 2 {
                rows[row][column + 1] = Cell(character: " ", faint: faint, isContinuation: true, bold: bold, grey: grey,
                                             inverse: inverse, background: background)
            }
            column += w
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\u{1B}":
                guard i + 1 < chars.count else { i += 1; continue }
                if chars[i + 1] == "[" {
                    var j = i + 2
                    var params = ""
                    while j < chars.count, let a = chars[j].asciiValue, !(0x40...0x7E).contains(a) {
                        params.append(chars[j])
                        j += 1
                    }
                    guard j < chars.count else { i = j; continue }
                    let final = chars[j]
                    let isPrivate = params.first.map { "?<=>".contains($0) } ?? false
                    if !isPrivate {
                        let numbers = params.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
                        switch final {
                        case "m":
                            var k = 0
                            while k < max(numbers.count, 1) {
                                let p = numbers.isEmpty ? 0 : (numbers[k] ?? 0)
                                switch p {
                                case 0:
                                    faint = false
                                    bold = false
                                    grey = false
                                    inverse = false
                                    background = false
                                case 1: bold = true
                                case 7: inverse = true
                                case 27: inverse = false
                                case 40...47, 100...107: background = true
                                case 49: background = false
                                case 22:
                                    faint = false
                                    bold = false
                                case 2: faint = true
                                case 39: grey = false
                                case 30...37, 91...97: grey = false
                                case 90: grey = true
                                case 38, 48, 58:
                                    // 38;5;n or 38;2;r;g;b: skip the colour's own numbers.
                                    let mode = k + 1 < numbers.count ? numbers[k + 1] : nil
                                    if p == 48 { background = mode == 5 || mode == 2 }
                                    if p == 38 {
                                        let at = { (i: Int) in k + i < numbers.count ? numbers[k + i] : nil }
                                        if mode == 5, let n = at(2) {
                                            grey = Self.isGrey(palette: n)
                                        } else if mode == 2, let r = at(2), let g = at(3), let b = at(4) {
                                            grey = Self.isGrey(red: r, green: g, blue: b)
                                        }
                                    }
                                    k += mode == 5 ? 2 : (mode == 2 ? 4 : 0)
                                default: break
                                }
                                k += 1
                            }
                        case "C":
                            column += max(1, numbers.first.flatMap { $0 } ?? 1)
                        case "H", "f":
                            let r = (numbers.first.flatMap { $0 } ?? 1) - 1
                            let col = (numbers.count > 1 ? (numbers[1] ?? 1) : 1) - 1
                            row = max(0, r)
                            column = max(0, col)
                            cursor = (row, column)
                        default: break
                        }
                    }
                    i = j + 1
                } else if chars[i + 1] == "]" {
                    // OSC: up to BEL or ST.
                    var j = i + 2
                    while j < chars.count, chars[j] != "\u{07}", !(chars[j] == "\u{1B}" && j + 1 < chars.count && chars[j + 1] == "\\") { j += 1 }
                    i = j < chars.count && chars[j] == "\u{07}" ? j + 1 : j + 2
                } else {
                    i += 2
                }
            case "\r\n", "\n":
                row += 1
                column = 0
                i += 1
            case "\r":
                column = 0
                i += 1
            default:
                if let a = c.asciiValue, a < 0x20 || a == 0x7F {
                    i += 1
                    continue
                }
                put(c)
                i += 1
            }
        }
    }

    func cell(row: Int, column: Int) -> Cell? {
        guard rows.indices.contains(row), rows[row].indices.contains(column) else { return nil }
        return rows[row][column]
    }

    func columnCount(row: Int) -> Int {
        rows.indices.contains(row) ? rows[row].count : 0
    }

    func text(row: Int, includeFaint: Bool) -> String {
        guard rows.indices.contains(row) else { return "" }
        var out = ""
        for cell in rows[row] {
            guard let cell else { out.append(" "); continue }
            if cell.isContinuation { continue }
            out.append(cell.faint && !includeFaint ? " " : cell.character)
        }
        return out
    }

    /// A mid grey, neither text colour nor near black or white: Claude Code's hints (153,153,153
    /// in its dark theme), the rules around its box (136,136,136).
    static func isGrey(red: Int, green: Int, blue: Int) -> Bool {
        let values = [red, green, blue]
        guard let low = values.min(), let high = values.max(), high - low <= 12 else { return false }
        return (80...185).contains((red + green + blue) / 3)
    }

    /// The greys of the 256-colour palette: bright black and the middle of the grey ramp.
    static func isGrey(palette index: Int) -> Bool {
        index == 8 || index == 59 || index == 102 || index == 145 || (240...249).contains(index)
    }

    /// Columns a character takes: two for East Asian wide characters and emoji.
    static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        if character.unicodeScalars.count > 1, character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        if scalar.properties.isEmojiPresentation { return 2 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    static func width(of text: String) -> Int {
        text.reduce(0) { $0 + width(of: $1) }
    }
}

/// The results of a pure function of a screen for the last few screens it was given: a screen
/// that did not change is not parsed again.
final class DeckRecentResults<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var recent: [(input: String, value: Value)] = []
    private let capacity: Int

    init(capacity: Int = 4) {
        self.capacity = capacity
    }

    /// Byte equality: `==` on strings compares them as Unicode, normalising both.
    private static func sameBytes(_ a: String, _ b: String) -> Bool {
        guard a.utf8.count == b.utf8.count else { return false }
        var a = a, b = b
        return a.withUTF8 { pa in
            b.withUTF8 { pb in pa.count == 0 || memcmp(pa.baseAddress!, pb.baseAddress!, pa.count) == 0 }
        }
    }

    func value(for input: String, compute: () -> Value) -> Value {
        lock.lock()
        if let index = recent.firstIndex(where: { Self.sameBytes($0.input, input) }) {
            let value = recent[index].value
            lock.unlock()
            return value
        }
        lock.unlock()
        let value = compute()
        lock.lock()
        var native = input
        native.makeContiguousUTF8()
        recent.insert((native, value), at: 0)
        if recent.count > capacity { recent.removeLast() }
        lock.unlock()
        return value
    }
}
