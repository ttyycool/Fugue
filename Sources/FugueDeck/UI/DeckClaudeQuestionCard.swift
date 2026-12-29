import SwiftUI

/// A question Claude Code (`AskUserQuestion`) or Cursor CLI (`AskQuestion`) asks in a terminal
/// tab, answerable here: one choice, several, or text of the user's own per question. The answer
/// is typed into the agent's picker in the terminal; answering there instead also takes the card away.
struct DeckClaudeQuestionCard: View {
    let question: DeckClaudePendingQuestion
    let palette: DeckPalette
    let sendShortcut: DeckSendShortcut
    let onSubmit: (DeckClaudeQuestionAnswer) -> Void
    let onSkip: (() -> Void)?

    @State private var selected: [Int: Set<Int>] = [:]
    @State private var custom: [Int: String] = [:]
    @State private var questionsHeight: CGFloat = 0

    static let maxQuestionsHeight: CGFloat = 440

    private struct QuestionsHeightKey: PreferenceKey {
        static var defaultValue: CGFloat { 0 }
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }

    init(
        question: DeckClaudePendingQuestion,
        palette: DeckPalette,
        initialSelection: [Int: Set<Int>] = [:],
        initialCustom: [Int: String] = [:],
        sendShortcut: DeckSendShortcut = .enter,
        onSubmit: @escaping (DeckClaudeQuestionAnswer) -> Void,
        onSkip: (() -> Void)? = nil
    ) {
        self.question = question
        self.palette = palette
        self.sendShortcut = sendShortcut
        self.onSubmit = onSubmit
        self.onSkip = onSkip
        _selected = State(initialValue: initialSelection)
        _custom = State(initialValue: initialCustom)
    }

    private var answer: DeckClaudeQuestionAnswer {
        DeckClaudeQuestionAnswer(
            selected: question.questions.indices.map { (selected[$0] ?? []).sorted() },
            custom: question.questions.indices.map { custom[$0] }
        )
    }

    private var isSteppedNext: Bool {
        question.supportsSkip
            && question.questions.count == 1
            && (question.current_question ?? 0) + 1 < (question.total_questions ?? 1)
    }

    var body: some View {
        let ready = answer.isComplete(for: question)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text(question.isAsyncQuestion ? "\(question.agentDisplayName) 在等你回答" : "\(question.agentDisplayName) 在终端里提问")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgTertiary)
            }

            // Several questions with long options scroll inside the card instead of pushing the
            // composer off the window.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(question.questions.enumerated()), id: \.offset) { index, q in
                        questionBlock(index: index, q)
                    }
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: QuestionsHeightKey.self, value: geo.size.height)
                })
            }
            .scrollIndicators(.automatic)
            .frame(height: questionsHeight > 0 ? min(questionsHeight, Self.maxQuestionsHeight) : nil)
            .onPreferenceChange(QuestionsHeightKey.self) { questionsHeight = $0 }

            HStack(spacing: 10) {
                Text(question.isAsyncQuestion ? "回答会作为一条消息发给 \(question.agentDisplayName)" : "回答会输入到终端里 \(question.agentDisplayName) 的选择器")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgTertiary)
                Spacer()
                if question.supportsSkip, let onSkip {
                    Button {
                        onSkip()
                    } label: {
                        Text("跳过")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6.5)
                            .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    submitIfComplete()
                } label: {
                    Text(isSteppedNext ? "下一题" : "提交回答")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.primaryButtonFg)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6.5)
                        .background(palette.primaryButtonBg, in: RoundedRectangle(cornerRadius: 8))
                        .opacity(ready ? 1 : 0.45)
                }
                .buttonStyle(.plain)
                .disabled(!ready)
                .deckHelp(sendShortcut.questionSubmitHelp(title: isSteppedNext ? "下一题" : "提交回答"))
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(palette.accent)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.borderStrong, lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.3 : 0.06), radius: 10, y: 2)
    }

    @ViewBuilder
    private func questionBlock(index: Int, _ q: DeckClaudePendingQuestion.Question) -> some View {
        let ownText = (custom[index] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !q.header.isEmpty {
                    Text(q.header)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(palette.accentSoft, in: Capsule())
                }
                Text(q.question)
                    .font(.system(size: 12.8, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .fixedSize(horizontal: false, vertical: true)
                if q.multi_select {
                    Text("可多选")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgTertiary)
                }
            }

            ForEach(Array(q.options.enumerated()), id: \.offset) { optionIndex, option in
                // A single-choice question answered with the user's own text has no option chosen.
                let chosen = (selected[index] ?? []).contains(optionIndex) && (q.multi_select || ownText.isEmpty)
                Button {
                    toggle(question: index, option: optionIndex, multi: q.multi_select)
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: q.multi_select
                              ? (chosen ? "checkmark.square.fill" : "square")
                              : (chosen ? "largecircle.fill.circle" : "circle"))
                            .font(.system(size: 12))
                            .foregroundStyle(chosen ? palette.accent : palette.fgTertiary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label)
                                .font(.system(size: 12.2, weight: .medium))
                                .foregroundStyle(palette.fg)
                            if !option.description.isEmpty {
                                Text(option.description)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(chosen ? palette.selectedBg : palette.cardBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(chosen ? palette.accent.opacity(0.55) : palette.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            DeckTextField(
                q.multi_select ? "另外写一个（会一起选上）…" : "或者输入自己的回答…",
                text: Binding(
                    get: { custom[index] ?? "" },
                    set: { custom[index] = $0 }
                ),
                palette: palette,
                sendShortcut: sendShortcut,
                onSubmit: submitIfComplete
            )
        }
    }

    /// The submit button, and Return in a question's own-answer field: the answer goes when
    /// every question has one.
    private func submitIfComplete() {
        let answer = answer
        guard answer.isComplete(for: question) else { return }
        onSubmit(answer)
    }

    private func toggle(question index: Int, option: Int, multi: Bool) {
        var picked = selected[index] ?? []
        if multi {
            if picked.contains(option) { picked.remove(option) } else { picked.insert(option) }
        } else {
            picked = [option]
            custom[index] = ""
        }
        selected[index] = picked
    }
}
