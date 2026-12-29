import SwiftUI

/// A side question asked with the agent's `/btw`, and its answer, beside the composer: muted,
/// apart from the conversation, which it is not part of (it is answered without the running turn).
/// A side chat shows whole, with a field to ask on in it. The card stands for what the terminal
/// shows: its ✕ closes that too.
struct DeckSideQuestionCard: View {
    let item: DeckSideQuestion
    let palette: DeckPalette
    var draft: Binding<String> = .constant("")
    var sendShortcut: DeckSendShortcut = .enter
    var onAskOn: () -> Void = {}
    let onDismiss: () -> Void

    static let maxAnswerHeight: CGFloat = 220
    /// Of a side chat, its questions included.
    static let maxChatHeight: CGFloat = 300
    /// A longer question is cut; its tooltip has all of it.
    static let maxQuestionLines = 6

    @State private var answerHeight: CGFloat = 0

    private struct AnswerHeightKey: PreferenceKey {
        static var defaultValue: CGFloat { 0 }
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                Text("顺便问")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .deckHelp(item.isChat || item.panelOpen ? "关闭，终端里的也一起关闭" : "移除这张卡片")
            }

            if item.isChat {
                chat
                if item.asksOn {
                    askOnField
                }
            } else {
                question(item.question)
                answer
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBg.opacity(palette.isDark ? 0.55 : 0.7), in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(palette.fgTertiary.opacity(0.55))
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(palette.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
    }

    private var askOnField: some View {
        let ready = item.sending == nil && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            DeckTextField("继续问…", text: draft, palette: palette, sendShortcut: sendShortcut, onSubmit: onAskOn)
            Button(action: onAskOn) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ready ? palette.primaryButtonFg : palette.fgTertiary)
                    .frame(width: 26, height: 26)
                    .background(ready ? palette.primaryButtonBg : palette.fg.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!ready)
            .deckHelp(sendShortcut.sendButtonHelp)
            .accessibilityLabel("发送")
        }
        .padding(.top, 2)
    }

    /// The side chat from its first question on, at its latest one.
    private var chat: some View {
        let exchanges = item.exchanges
        return ScrollViewReader { scroller in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(exchanges.enumerated()), id: \.offset) { index, exchange in
                        VStack(alignment: .leading, spacing: 8) {
                            question(exchange.question)
                            reply(exchange)
                        }
                        .id(index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { geo in
                    Color.clear.preference(key: AnswerHeightKey.self, value: geo.size.height)
                })
            }
            .scrollIndicators(.automatic)
            .frame(height: answerHeight > 0 ? min(answerHeight, Self.maxChatHeight) : nil)
            .onPreferenceChange(AnswerHeightKey.self) { answerHeight = $0 }
            // Another question, or its answer: from the question on.
            .onChange(of: answerHeight) { _, _ in scroller.scrollTo(exchanges.count - 1, anchor: .top) }
            .onAppear { scroller.scrollTo(exchanges.count - 1, anchor: .top) }
        }
    }

    @ViewBuilder
    private func reply(_ exchange: DeckSideExchange) -> some View {
        switch exchange.state {
        case .asking where item.waitsForTurn:
            note("本轮结束后显示回答，可先在终端里查看")
        case .asking where item.waitsForFirstMessage:
            note("主对话发出第一条消息后显示回答，可先在终端里查看")
        case .answered:
            DeckMarkdownView(markdown: exchange.answer, palette: palette)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        case .asking:
            answering
        case .unanswered where item.waitsForFirstMessage:
            note("\(item.agent ?? "Codex") 要等主对话发出第一条消息后才能顺便问，之后再问一次")
        case .unanswered, .terminalOnly:
            note("\(item.agent ?? "Claude") 没有给出回答，可以再问一次")
        }
    }

    private var answering: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("回答中…")
                .font(.system(size: 12))
                .foregroundStyle(palette.fgTertiary)
        }
    }

    /// At the right in a bubble, as the conversation shows a prompt: plain text over the answer
    /// read as the answer's first paragraph.
    private func question(_ text: String) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 56)
            Text(text)
                .font(.system(size: 12.8))
                .foregroundStyle(palette.fg)
                .lineSpacing(2)
                .lineLimit(Self.maxQuestionLines)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(palette.userBubbleBg, in: RoundedRectangle(cornerRadius: 13))
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(palette.border, lineWidth: 1))
                .deckHelp(text.count > 120 || text.contains("\n") ? text : "")
        }
    }

    @ViewBuilder
    private var answer: some View {
        switch item.state {
        case .asking where item.waitsForTurn:
            note("本轮结束后显示回答，可先在终端里查看")
        case .asking:
            answering
        case .terminalOnly:
            note("回答只显示在这个标签页的终端里")
        case .unanswered:
            note(item.inSideChat || item.agent == "Codex" ? "\(item.agent ?? "Claude") 没有给出回答，可以再问一次" : "回答面板在 Fugue Agents 读到回答前关闭了")
        case .answered:
            VStack(alignment: .leading, spacing: 4) {
                ScrollView(.vertical) {
                    answerText
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: AnswerHeightKey.self, value: geo.size.height)
                        })
                }
                .scrollIndicators(.automatic)
                .frame(height: answerHeight > 0 ? min(answerHeight, Self.maxAnswerHeight) : nil)
                .onPreferenceChange(AnswerHeightKey.self) { answerHeight = $0 }
                if item.answerIsPartial {
                    note("回答比终端面板长，这里是已读到的部分")
                }
            }
        }
    }

    /// A side chat's answer comes from its log as Markdown; a panel's off the screen.
    @ViewBuilder
    private var answerText: some View {
        if item.isMarkdown {
            DeckMarkdownView(markdown: item.answer, palette: palette)
        } else {
            Text(item.answer)
                .font(.system(size: 12.8))
                .foregroundStyle(palette.fg)
                .lineSpacing(2)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(palette.fgTertiary)
    }
}
