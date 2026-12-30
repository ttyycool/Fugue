import AppKit
import SwiftUI

/// One row of the conversation (`DeckConversationListView`).
///
/// A user message or a command is one row. An assistant turn is cut into rows: what the agent said
/// and the work it did next (`rowStarts`). A working turn can hold hundreds of steps; as a single
/// row, every one of them was a live view, and each new step made SwiftUI walk them all, which held
/// the main thread for a quarter of a second per step. Cut up, only the rows near the viewport
/// exist, and a new step touches the last row alone.
struct DeckConversationRow: Identifiable {
    enum Content {
        case turn(DeckTranscriptTurn)
        case assistant(DeckAssistantChunk)
    }

    /// The turn's id for its first row, so a saved scroll position that names a turn still
    /// finds it. A later row of a turn read from a log is named after its first segment, which is
    /// the same whichever part of the turn was read; one of any other turn by its place in it.
    let id: String
    /// The turn the row shows (part of): what Select All in a selection takes.
    let turnID: String
    let content: Content
    /// Not the first row of its turn: it sits closer to the row above.
    let continuesTurn: Bool

    /// The most segments in a row: a run of text with no work in it is cut there.
    static let segmentsPerRow = 6

    /// Where the rows of a turn start among its segments: at the first one, and at every text or
    /// remark that comes after work.
    ///
    /// Nothing before a place decides whether a row starts there. A turn whose beginning was not
    /// read (the end of the log, shown while the rest is read; a long turn the reader's window
    /// moved into) has the rows the whole turn has, but for the one it was cut in. Counted from
    /// the first segment instead, all of them were different, and replacing the log's end by the
    /// whole read built the conversation on screen a second time.
    static func rowStarts(_ segments: [DeckTurnSegment]) -> [Int] {
        var starts = [0]
        for index in segments.indices.dropFirst() {
            let followsWork = !segments[index].isWork && segments[index - 1].isWork
            if followsWork || index - starts[starts.count - 1] >= segmentsPerRow { starts.append(index) }
        }
        return starts
    }

    static func rows(
        for turns: [DeckTranscriptTurn],
        lastTurnIsWorking: Bool,
        cache: DeckTurnSegmentCache? = nil
    ) -> [DeckConversationRow] {
        var rows: [DeckConversationRow] = []
        rows.reserveCapacity(turns.count)
        let lastIndex = turns.count - 1
        var kept: [String: DeckTurnSegmentCache.Entry] = [:]
        defer { cache?.entries = kept }
        for (index, turn) in turns.enumerated() {
            switch turn.kind {
            case .user, .command, .system, .notice:
                // A prompt sent with a handoff shows as the request it carries.
                rows.append(DeckConversationRow(id: turn.id, turnID: turn.id, content: .turn(DeckHandoffPrompt.shown(turn)), continuesTurn: false))
            case .assistant:
                let segments: [DeckTurnSegment]
                if let entry = cache?.entries[turn.id], entry.turn == turn {
                    segments = entry.segments
                    // The turn just compared, not the equal one kept: a log read again makes every
                    // string anew, and comparing those letter by letter costs, once, not on every
                    // refresh until the turn changes.
                    kept[turn.id] = .init(turn: turn, segments: segments)
                } else {
                    segments = DeckTurnSegment.segments(for: turn)
                    if cache != nil { kept[turn.id] = .init(turn: turn, segments: segments) }
                }
                // As before: the tail shows as working until the answer's text arrives.
                let working = lastTurnIsWorking && index == lastIndex && turn.text.isEmpty
                let footerText = turn.text.isEmpty ? nil : turn.text
                let starts = rowStarts(segments)
                for (chunk, start) in starts.enumerated() {
                    let isLast = chunk == starts.count - 1
                    let id = chunk == 0 ? turn.id : turn.logOffset == nil ? "\(turn.id)#\(chunk)" : segments[start].id
                    rows.append(DeckConversationRow(
                        id: id,
                        turnID: turn.id,
                        content: .assistant(DeckAssistantChunk(
                            segments: Array(segments[start..<(isLast ? segments.count : starts[chunk + 1])]),
                            activeTail: working && isLast,
                            footerText: isLast ? footerText : nil
                        )),
                        continuesTurn: chunk > 0
                    ))
                }
            }
        }
        return rows
    }
}

/// The segments of the turns on screen, kept between refreshes. The conversation is rebuilt for
/// every streamed delta and every refresh, and all but the last turn are the same each time.
final class DeckTurnSegmentCache {
    struct Entry {
        let turn: DeckTranscriptTurn
        let segments: [DeckTurnSegment]
    }
    var entries: [String: Entry] = [:]
}

/// A few consecutive segments of an assistant turn.
struct DeckAssistantChunk {
    let segments: [DeckTurnSegment]
    /// The agent is working on this chunk's last segment.
    let activeTail: Bool
    /// The turn's answer, on the turn's last chunk: what Quote and Copy act on.
    let footerText: String?

    func showsTheSame(as other: DeckAssistantChunk) -> Bool {
        activeTail == other.activeTail
            && footerText == other.footerText
            && segments.count == other.segments.count
            && zip(segments, other.segments).allSatisfy { $0.showsTheSame(as: $1) }
    }
}

struct DeckAssistantChunkRow: View, Equatable {
    let chunk: DeckAssistantChunk
    let agentName: String
    let palette: DeckPalette
    let onQuote: (String) -> Void
    /// The pointer came onto the row: the conversation makes its text selectable.
    var onPointerEnter: () -> Void = {}

    @State private var hovered = false
    @State private var copied = false

    /// The callback acts on the store with the text it is handed, so a row is fully described
    /// by what it shows.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agentName == rhs.agentName
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.chunk.showsTheSame(as: rhs.chunk)
    }

    var body: some View {
        let lastIndex = chunk.segments.count - 1
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(chunk.segments.enumerated()), id: \.element.id) { index, segment in
                DeckTurnSegmentView(
                    segment: segment,
                    isActiveTail: chunk.activeTail && index == lastIndex,
                    palette: palette
                )
                .equatable()
            }

            if let footerText = chunk.footerText {
                HStack(spacing: 12) {
                    Text(agentName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgTertiary)

                    Spacer()

                    Button {
                        onQuote(footerText)
                    } label: {
                        Label("引用", systemImage: "quote.opening")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .deckHelp("引用到下一条消息（选中了文字时只引用选中的部分）")

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(footerText, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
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
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .deckHelp("复制这条回复")
                }
                .padding(.top, 2)
                .opacity(hovered ? 1 : 0)
                .animation(.easeInOut(duration: 0.12), value: hovered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
            if inside { onPointerEnter() }
        }
    }
}

extension DeckConversationRow {
    /// What the row shows is the same as `other` shows: its measured height stays right.
    func showsTheSame(as other: DeckConversationRow) -> Bool {
        guard id == other.id, continuesTurn == other.continuesTurn else { return false }
        switch (content, other.content) {
        case (.turn(let a), .turn(let b)): return a == b
        case (.assistant(let a), .assistant(let b)): return a.showsTheSame(as: b)
        default: return false
        }
    }

    /// A rough height before the row is measured (the list counts it until the row is reached).
    func estimatedHeight(width: CGFloat) -> CGFloat {
        let top: CGFloat = continuesTurn ? 10 : 0
        switch content {
        case .turn(let turn):
            return top + 34 + Self.estimatedTextHeight(turn.text, width: width - (turn.kind == .user ? 80 : 0))
        case .assistant(let chunk):
            var h: CGFloat = top
            for segment in chunk.segments {
                switch segment {
                case .commentary(_, let text), .text(_, let text): h += 10 + Self.estimatedTextHeight(text, width: width)
                case .work(_, let items): h += 10 + CGFloat(items.count) * 26
                }
            }
            if chunk.footerText != nil { h += 28 }
            return max(24, h)
        }
    }

    static func estimatedTextHeight(_ text: String, width: CGFloat) -> CGFloat {
        let perLine = max(12, width / 7.4)
        var lines: CGFloat = 0
        var run = 0
        for unit in text.utf16 {
            if unit == 10 {
                lines += max(1, (CGFloat(run) / perLine).rounded(.up)) * (run == 0 ? 0.6 : 1)
                run = 0
            } else {
                run += 1
            }
        }
        lines += max(1, (CGFloat(run) / perLine).rounded(.up))
        return lines * 20
    }
}
