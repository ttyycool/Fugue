import Foundation

/// A question in a side chat, and its answer.
public struct DeckSideExchange: Equatable, Sendable {
    public var question: String
    public var state: DeckSideQuestion.State
    public var answer: String
}

/// A side question asked with Claude Code's `/btw`: answered while the main turn goes on, never
/// part of the conversation. Since 2.1.354 it is asked in a side chat, a pane at the right of the
/// terminal (`DeckClaudeSideChatPane`), and its answer is in the session's log (`DeckSideChat`).
///
/// Claude Code 2.1.339 wrote neither the question nor its answer to the session log (checked in a
/// live session: no record of either, in the log or elsewhere under `~/.claude`); the answer only
/// showed in a panel at the bottom of its terminal, where the input box was, until Esc or Space
/// closed it. Deck reads the answer from that panel.
public struct DeckSideQuestion: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Typed; the panel has not shown an answer yet.
        case asking
        case answered
        /// The panel closed before an answer showed (closed in the terminal, or by Deck to send),
        /// or the side chat gave none.
        case unanswered
        /// The terminal's screen cannot be read from here (another host): the answer shows there only.
        case terminalOnly
    }

    public let id: String
    /// Of a chat that was asked on: its latest one.
    public private(set) var question: String
    public let askedAt: Date
    public var state: State
    /// The answer as far as Deck has seen it, rows wrapped by the terminal joined again.
    public var answer: String
    /// The panel shows rows above or below the part Deck has read.
    public var answerIsPartial: Bool
    /// Claude Code's panel is open in the terminal: it holds the input box until it is closed.
    public var panelOpen: Bool
    /// The answer's rows as the panel shows them, the parts seen while scrolling it put together.
    var rows: [String]
    /// The width the rows were wrapped to.
    var rowWidth: Int
    /// The panel showed this question at least once.
    var seenInPanel = false

    /// Asked in the side chat: the answer comes with the log, whether its pane stays open or not.
    public var inSideChat = false
    /// The main turn still runs: Claude Code writes the side chat's answers to its log only when
    /// the turn is over, however long the terminal has shown them.
    public private(set) var waitsForTurn = false
    /// When that turn was over.
    private var turnOverAt: Date?
    /// What the side chat's log held last when the question was asked: not its answer, also when
    /// the same was asked before.
    var loggedBefore: DeckSideChat?

    /// The server tells of it (`DeckServerSideQuestion`): the name of the agent it was asked. Nil
    /// for one of Claude Code's that is read here, where the server is older.
    public private(set) var agent: String?
    public var fromServer: Bool { agent != nil }
    var serverID: String?
    /// The answer is Markdown.
    public private(set) var isMarkdown = false
    /// More of the answer may come.
    var streaming = false

    /// A side chat as the server tells it: the card shows it as long as the terminal does.
    public private(set) var isChat = false
    /// What was asked and answered in the chat before `question`.
    public private(set) var earlier: [DeckSideExchange] = []
    /// It can be asked on from here.
    public private(set) var asksOn = false
    /// Claude Code has no log yet: the answer comes with the conversation's first message.
    public private(set) var waitsForFirstMessage = false
    /// Asked on just now, on its way into the terminal.
    var sending: String?

    /// The chat from its first question on, with the one on its way.
    public var exchanges: [DeckSideExchange] {
        var all = earlier + [DeckSideExchange(question: question, state: state, answer: answer)]
        // Not twice, once the server has seen it in the terminal.
        if let sending, state != .asking || !Self.sameQuestion(sending, shownAs: question) {
            all.append(DeckSideExchange(question: sending, state: .asking, answer: ""))
        }
        return all
    }

    /// How long the side chat may take to answer, apart from the turn its answer waits for.
    static let sideChatLimit: TimeInterval = 15 * 60
    /// How long a question just typed may go without its panel showing before it counts as closed.
    static let panelGrace: TimeInterval = 5

    public init(id: String = UUID().uuidString, question: String, askedAt: Date = Date(), state: State = .asking) {
        self.id = id
        self.question = question
        self.askedAt = askedAt
        self.state = state
        self.answer = ""
        self.answerIsPartial = false
        self.panelOpen = state == .asking
        self.rows = []
        self.rowWidth = 0
    }

    /// One the server tells of.
    init(question: String, askedAt: Date = Date(), agent: String) {
        self.init(question: question, askedAt: askedAt)
        self.agent = agent
        panelOpen = false
        streaming = true
    }

    mutating func take(_ told: DeckServerSideQuestion) {
        serverID = told.id
        isChat = told.chat == true
        asksOn = isChat && told.asks == true
        if isChat { question = told.question }
        earlier = isChat ? (told.exchanges ?? []).dropLast().map {
            DeckSideExchange(question: $0.question, state: Self.state($0.state), answer: $0.answer)
        } : []
        waitsForTurn = told.waits == "turn"
        waitsForFirstMessage = told.waits == "first_message"
        state = Self.state(told.state)
        answer = told.answer
        isMarkdown = told.markdown
        answerIsPartial = told.partial
        streaming = told.streaming
        panelOpen = told.panel_open
    }

    private static func state(_ told: String) -> State {
        told == "answered" ? .answered : told == "unanswered" ? .unanswered : .asking
    }

    /// The panel as just read: the answer, when the panel shows this question. No panel closes
    /// it, unless the question was typed so recently that the panel may not show yet; `closed`
    /// says it is closed for certain.
    mutating func update(from panel: DeckClaudeSidePanel?, closed: Bool = false, now: Date = Date()) {
        guard let panel else {
            guard closed || seenInPanel || now.timeIntervalSince(askedAt) > Self.panelGrace else { return }
            if panelOpen {
                panelOpen = false
                if state == .asking { state = .unanswered }
            }
            return
        }
        guard let shown = panel.selectedQuestion, Self.sameQuestion(question, shownAs: shown) else { return }
        panelOpen = true
        seenInPanel = true
        guard !panel.answering, !panel.answerRows.isEmpty else { return }
        let shownRows = panel.answerRows
        if rows.isEmpty || rowWidth != panel.answerWidth {
            rows = shownRows
        } else if !panel.hasMoreAbove {
            // The panel's top: the answer's first rows, more of them as it streams in. Rows seen
            // further down stay while the panel is scrolled back up.
            if !(rows.count > shownRows.count && Array(rows.prefix(shownRows.count)) == shownRows) { rows = shownRows }
        } else {
            rows = Self.merge(rows, shownRows)
        }
        rowWidth = panel.answerWidth
        answer = DeckClaudeSidePanel.unwrap(rows, width: panel.answerWidth)
        answerIsPartial = panel.hasMoreBelow
        state = .answered
    }

    /// Still to be followed on the screen: the panel is open, or the side chat has not answered.
    var isFollowed: Bool { !fromServer && (panelOpen || (inSideChat && state == .asking)) }

    /// The side chat's pane as just read (nil: closed, it answers all the same); `busy`: the
    /// conversation's turn runs.
    mutating func follow(_ pane: DeckClaudeSideChatPane?, busy: Bool = false, now: Date = Date()) {
        inSideChat = true
        panelOpen = false
        guard state == .asking else { return }
        if waitsForTurn, !busy { turnOverAt = now }
        waitsForTurn = busy
        let gaveNone = pane.map { pane in
            pane.unanswered && !pane.answering && pane.question.map { Self.sameQuestion(question, shownAs: $0) } == true
        } ?? false
        if gaveNone || (!busy && now.timeIntervalSince(turnOverAt ?? askedAt) > Self.sideChatLimit) { state = .unanswered }
    }

    /// The side chat's latest exchange, from the log. False when it is not this question's answer.
    @discardableResult
    mutating func take(_ logged: DeckSideChat) -> Bool {
        guard !fromServer, !logged.answer.isEmpty, !logged.isSameExchange(as: loggedBefore),
              Self.sameQuestion(question, shownAs: logged.question) else { return false }
        inSideChat = true
        isMarkdown = true
        panelOpen = false
        answer = logged.answer
        answerIsPartial = false
        state = .answered
        return true
    }

    /// The question as the panel shows it: whole, or cut with "…" where its row ends.
    static func sameQuestion(_ asked: String, shownAs shown: String) -> Bool {
        func squeezed(_ s: String) -> String { s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(String.init).joined() }
        let a = squeezed(asked)
        var s = squeezed(shown)
        if s.hasSuffix("…") {
            s.removeLast()
            return !s.isEmpty && a.hasPrefix(s)
        }
        return a == s
    }

    /// `next`, read after scrolling the panel down, after `seen`: the rows both show once.
    static func merge(_ seen: [String], _ next: [String]) -> [String] {
        guard !seen.isEmpty else { return next }
        // Already all seen (scrolled back up, or not scrolled).
        if next.count <= seen.count {
            for start in 0...(seen.count - next.count) where Array(seen[start..<(start + next.count)]) == next {
                return seen
            }
        }
        for overlap in stride(from: min(seen.count, next.count), through: 1, by: -1)
        where Array(seen.suffix(overlap)) == Array(next.prefix(overlap)) {
            return seen + next.dropFirst(overlap)
        }
        return seen + next
    }
}

/// Claude Code's `/btw` panel as its terminal screen shows it (2.1.339):
///
///     ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
///       /btw an earlier side question
///       /btw the one shown, "/btw " in bold (cut with … when longer than the row)
///
///         its answer, or "✻ Answering…"                         ↓
///
///       ↑/↓ to scroll · ⇧←/→ to browse · c to copy · f to fork · Esc to close
///
/// It replaces the input box: keys go to it (c copies, f forks, x clears its history, ↑/↓
/// scroll) and Esc or Space closes it.
struct DeckClaudeSidePanel: Equatable {
    /// Every side question of the session, oldest first.
    var questions: [String]
    /// The one whose answer shows.
    var selectedQuestion: String?
    var answering: Bool
    /// The answer's rows on screen, the indent removed.
    var answerRows: [String]
    /// Columns the answer is wrapped to.
    var answerWidth: Int
    var hasMoreAbove: Bool
    var hasMoreBelow: Bool

    static func parse(vt: String) -> DeckClaudeSidePanel? {
        parsed.value(for: vt) { parse(screen: DeckVTScreen(vt: vt)) }
    }

    private static let parsed = DeckRecentResults<DeckClaudeSidePanel?>()

    static func parse(screen: DeckVTScreen) -> DeckClaudeSidePanel? {
        let rows = screen.rows
        func plain(_ row: Int) -> String { screen.text(row: row, includeFaint: true) }
        guard let top = rows.indices.last(where: { row in
            let t = plain(row).trimmingCharacters(in: .whitespaces)
            return t.count >= 10 && t.allSatisfy { $0 == "▔" }
        }) else { return nil }
        let columns = DeckVTScreen.width(of: plain(top).trimmingCharacters(in: .whitespaces))
        let below = Array((top + 1)..<rows.count)
        guard let footerEnd = below.last(where: { plain($0).lowercased().contains("esc to close") }) else { return nil }

        var questions: [String] = []
        var selected: String?
        var row = top + 1
        while row < footerEnd {
            let text = plain(row)
            guard text.hasPrefix("  /btw") else { break }
            let question = String(text.dropFirst("  /btw".count)).trimmingCharacters(in: .whitespaces)
            questions.append(question)
            if screen.cell(row: row, column: 2)?.bold == true { selected = question }
            row += 1
        }
        guard !questions.isEmpty else { return nil }
        // The footer may take two rows; it starts after the blank row under the answer.
        var footerStart = footerEnd
        while footerStart - 1 > row, !plain(footerStart - 1).trimmingCharacters(in: .whitespaces).isEmpty {
            footerStart -= 1
        }

        var answer: [String] = []
        var above = false
        var belowMore = false
        for r in row..<footerStart {
            var text = plain(r)
            while text.last == " " { text.removeLast() }
            // The scroll marks sit in the last column.
            if let last = text.last, last == "↑" || last == "↓", DeckVTScreen.width(of: text) >= columns - 1 {
                if last == "↑" { above = true } else { belowMore = true }
                text.removeLast()
                while text.last == " " { text.removeLast() }
            }
            var indent = 0
            while indent < 4, text.first == " " {
                text.removeFirst()
                indent += 1
            }
            answer.append(text)
        }
        while answer.first?.isEmpty == true { answer.removeFirst() }
        while answer.last?.isEmpty == true { answer.removeLast() }
        let answering = answer.count == 1 && answer[0].hasSuffix("Answering…")
        return DeckClaudeSidePanel(
            questions: questions,
            selectedQuestion: selected ?? questions.last,
            answering: answering,
            answerRows: answering ? [] : answer,
            answerWidth: max(10, columns - 6),
            hasMoreAbove: above,
            hasMoreBelow: belowMore
        )
    }

    /// Rows the terminal wrapped joined again, the way Claude Code wraps (words split at spaces
    /// go to the next row whole; a word longer than a row, CJK text without spaces, is cut to
    /// fill it). A full row (a few columns short when a wide character did not fit) was cut
    /// inside the text; a shorter one whose next row's first word would not have fit after it
    /// was wrapped at a space. Blank rows and other line ends stay.
    static func unwrap(_ rows: [String], width: Int) -> String {
        var out = ""
        var previousWidth: Int?
        for row in rows {
            let content = row.trimmingCharacters(in: .whitespaces)
            defer { previousWidth = content.isEmpty ? nil : DeckVTScreen.width(of: row) }
            guard let previous = previousWidth, !content.isEmpty else {
                if previousWidth != nil || !out.isEmpty { out += "\n" }
                out += row
                continue
            }
            let firstIsWide = content.first.map { DeckVTScreen.width(of: $0) == 2 } ?? false
            let lastIsWide = out.last.map { DeckVTScreen.width(of: $0) == 2 } ?? false
            let firstWord = content.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            if previous >= width || (previous >= width - 3 && (firstIsWide || lastIsWide)) {
                out += content
            } else if previous + 1 + min(DeckVTScreen.width(of: firstWord), width) > width {
                out += " " + content
            } else {
                out += "\n" + row
            }
        }
        return out
    }
}
