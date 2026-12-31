import AppKit
import SwiftUI

/// The composer, laid out like t3code's (`ChatComposer.tsx`, `ComposerSurface.tsx`):
/// - docked above the card: plan checklist, approval or question card, agent handoff, `@` / `/` list;
/// - the card: a two-line editor, then a footer with `+` on the left and, on the right, the
///   model picker, permissions, Plan, context meter and send / steer / stop;
/// - under the card: host, folder and branch.
public struct DeckComposerView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let focusRequestCount: Int

    @State private var editorHeight: CGFloat = Self.editorMinHeight
    @State private var historyIndex: Int?
    @State private var stashedDraftBeforeHistory: String = ""
    @State private var autocompleteIndex: Int = 0
    @State private var planCollapsed: Bool = false
    /// Added to the parent's focus requests when the + menu puts the caret back in the editor.
    @State private var localFocusRequests: Int = 0

    public init(store: DeckStore, palette: DeckPalette, focusRequestCount: Int = 0) {
        self.store = store
        self.palette = palette
        self.focusRequestCount = focusRequestCount
    }

    /// Two lines, like t3code's `min-h-[calc(2lh+…)]`; it grows to about nine.
    static let editorMinHeight: CGFloat = 54
    static let editorMaxHeight: CGFloat = 208
    /// The card's rounded corners (its background, hairline and drop target).
    static let cardCornerRadius: CGFloat = 16

    private enum PopoverMode {
        case slash(query: String, items: [DeckComposerCommand])
        case mention(query: String, entries: [DeckMentionEntry], changed: Set<String>)
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { store.draftText(for: store.activeComposerKey) },
            set: { newVal in
                store.setDraftText(newVal, for: store.activeComposerKey)
                historyIndex = nil
                autocompleteIndex = 0
            }
        )
    }

    private var currentDraft: String {
        store.draftText(for: store.activeComposerKey)
    }

    /// `/` at the start of the draft lists the agent's commands; `@` after a space lists files
    /// and folders. A command typed out in full needs no list: Enter sends it.
    private var activePopover: PopoverMode? {
        let trimmedStart = currentDraft.drop(while: { $0 == " " || $0 == "\n" })
        if trimmedStart.hasPrefix("/") && !trimmedStart.contains(" ") && !trimmedStart.contains("\n") {
            let q = String(trimmedStart.dropFirst())
            let commands = store.composerCommands
            if commands.contains(where: { $0.name == q && $0.argumentHint == nil && $0.action == .insert }) {
                return nil
            }
            let matches = DeckComposerCommandCatalog.filter(commands, query: q)
            return matches.isEmpty ? nil : .slash(query: q, items: matches)
        }

        if let atRange = currentDraft.range(of: "@", options: .backwards) {
            let beforeAt = atRange.lowerBound == currentDraft.startIndex
                ? Character(" ")
                : currentDraft[currentDraft.index(before: atRange.lowerBound)]
            let token = String(currentDraft[atRange.upperBound...])
            if (beforeAt.isWhitespace || beforeAt == "\n") && !token.contains(" ") && !token.contains("\n") {
                let matches = store.composerMentionMatches(query: token)
                return matches.isEmpty ? nil : .mention(query: token, entries: matches, changed: Set(store.composerChangedPaths))
            }
        }
        return nil
    }

    /// Who wrote the passage and, when it is not from this agent's own conversation, where it is from.
    private func quoteCardHeading(_ quote: DeckQuote) -> String {
        deckQuoteCardHeading(author: quote.author, isExcerpt: quote.isExcerpt,
                             origin: DeckQuoteOrigin.of(quote, sentTo: store.composerQuoteDestination))
    }

    /// Quotes made in other threads and not sent there: brought here, they go with this prompt.
    private func quotesElsewhereStrip(_ waiting: [DeckQuote]) -> some View {
        var titles: [String] = []
        for quote in waiting {
            let title = quote.source.threadTitle.isEmpty ? "另一个会话" : "「\(quote.source.threadTitle)」"
            if !titles.contains(title) { titles.append(title) }
        }
        let from = titles.count > 1 ? "\(titles[0]) 等 \(titles.count) 个会话" : (titles.first ?? "另一个会话")
        return HStack(spacing: 8) {
            Image(systemName: "text.quote")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.fgTertiary)
            Text("\(from)有 \(waiting.count) 条未发送的引用")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button("引用到这里") { store.bringQuotesHere() }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.accent)
                .deckHelp("把这些引用移到这里，随这条消息一起发给当前的 agent")
            Button {
                store.discardQuotesElsewhere()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .deckHelp("丢弃这些引用")
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
    }

    /// A quoted passage: who wrote it and its first lines. Sent as a quote ahead of the prompt.
    private func quoteCard(_ quote: DeckQuote) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1)
                .fill(palette.accent.opacity(0.7))
                .frame(width: 2.5)
            VStack(alignment: .leading, spacing: 2) {
                Text(quoteCardHeading(quote))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ForEach(Array(quote.previewLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            Button {
                store.removeQuote(id: quote.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .deckHelp("移除引用")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
        .deckHelp(quote.text)
    }

    public var body: some View {
        // Not "working" while only background work runs: send, not stop, as in Claude Code.
        let activity = store.activeComposerActivity
        let hasSendableContent = !currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !store.activeContextChips.isEmpty

        let hasPendingPromptGate = store.activePendingUserInput != nil
            || store.activeClaudeQuestion != nil
            || store.activePendingApproval != nil
            || store.activeTranscript?.approval != nil
            || store.activeTranscript?.interstitial != nil

        VStack(spacing: 0) {
            LinearGradient(
                colors: [palette.canvasBg.opacity(0), palette.canvasBg],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 12)
            .allowsHitTesting(false)

            VStack(spacing: 8) {
                // 0. Active / paused / completed `/goal` banner (Cursor CLI CreateGoal / UpdateGoal):
                // the conversation's standing objective, so first, above the turn's to-do list and
                // the cards that ask for an answer (questions, approvals, `/btw`), which stay
                // nearest the editor.
                if let goal = store.visibleGoalState {
                    DeckGoalBannerView(
                        goal: goal,
                        palette: palette,
                        onResume: goal.status == .paused ? { store.resumePausedGoal() } : nil,
                        onDismiss: goal.status == .complete ? { store.dismissCompletedGoal(goal) } : nil
                    )
                }

                // 1. Live Plan Checklist (Codex Desktop `turn/plan/updated`; compacts to 1 row when approval gate is active)
                if !store.activePlanSteps.isEmpty {
                    dockedPlanChecklist(store.activePlanSteps, forceCompactWhenGated: hasPendingPromptGate)
                }
                // 1.1. A terminal tab's agent's to-do list (fugue-server's `activity.todos`): on
                // top, farthest from the editor, and folded to one line while a question, an
                // approval or a side question below it needs the room.
                else if let todos = store.activeTodos {
                    DeckTodoCard(
                        todos: todos,
                        folded: store.todoCardFolded(todos, crowded: hasPendingPromptGate || store.activeSideQuestion != nil),
                        palette: palette,
                        onToggle: {
                            let folded = store.todoCardFolded(todos, crowded: hasPendingPromptGate || store.activeSideQuestion != nil)
                            withAnimation(.easeInOut(duration: 0.14)) { store.setTodoCardExpanded(folded) }
                        },
                        loadHistory: { try await store.fetchActiveTodoHistory() }
                    )
                }

                // 2. Pending Ask-User Questions (`item/tool/requestUserInput`)
                if let userInputReq = store.activePendingUserInput {
                    DeckUserInputCard(request: userInputReq, palette: palette, sendShortcut: store.sendShortcut) { answers in
                        store.respondToAppServerUserInput(answersByQuestionID: answers)
                    }
                }
                // 2.5. Interactive Q&A in a terminal tab (Claude / Cursor / Codex / TRAE / Antigravity)
                else if let claudeQuestion = store.activeClaudeQuestion {
                    let draft = store.claudeQuestionDrafts[claudeQuestion.tool_use_id]
                    DeckClaudeQuestionCard(
                        question: claudeQuestion,
                        palette: palette,
                        initialSelection: draft?.selectionByQuestion ?? [:],
                        initialCustom: draft?.customByQuestion ?? [:],
                        sendShortcut: store.sendShortcut,
                        onSubmit: { answer in
                            store.answerClaudeQuestion(claudeQuestion, answer: answer)
                        },
                        onSkip: claudeQuestion.supportsSkip ? {
                            store.skipClaudeQuestion(claudeQuestion)
                        } : nil
                    )
                    .id(claudeQuestion.tool_use_id)
                }
                // 3. Pending App-Server Command/File Approval (`item/*/requestApproval`)
                else if let appReq = store.activePendingApproval {
                    dockedAppServerApprovalCard(appReq)
                }
                // 3.5. A screen the agent shows before it takes prompts (trust, hooks, update)
                else if let gate = store.activeTranscript?.interstitial {
                    dockedInterstitialCard(gate)
                }
                // 4. Fallback PTY Approval Banner (Track B)
                else if let approval = store.activeTranscript?.approval {
                    dockedLegacyApprovalBanner(approval)
                }

                // 4.2. A side question (`/btw`) and its answer, apart from the turn
                if let side = store.activeSideQuestion {
                    DeckSideQuestionCard(
                        item: side,
                        palette: palette,
                        draft: Binding(get: { store.sideQuestionDraft }, set: { store.sideQuestionDraft = $0 }),
                        sendShortcut: store.sendShortcut,
                        onAskOn: { store.askOnInSideQuestion(id: side.id) },
                        onDismiss: { store.dismissSideQuestion(id: side.id) }
                    )
                    .id(side.id)
                }

                // 4.5. T3 Code Hairline Cross-Agent Handoff Divider
                // Not for a conversation with nothing in it: there is nothing to hand over.
                if let pending = store.pendingAgentSwitch, store.pendingAgentSwitchHandsOver {
                    dockedAgentHandoffDivider(pending)
                }

                // 4.6. The registered command the message below was for is being started, or did not start.
                if let starting = store.startingCommandName {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).scaleEffect(0.8)
                        Text("正在启动 \(starting)…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.fgSecondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                } else if let failure = store.activeCommandFailure {
                    DeckCommandFailureCard(
                        failure: failure,
                        palette: palette,
                        onRetry: { store.retryCommandLaunch() },
                        onOpenSettings: store.effectiveComposerIsLocal
                            ? { DeckSettingsWindow.shared.show(store: store, page: .server(.agentCommands)) } : nil
                    )
                }

                // 6. Floating Glass Composer Card
                VStack(spacing: 0) {
                    let quotesElsewhere = store.quotesWaitingElsewhere
                    if !quotesElsewhere.isEmpty {
                        quotesElsewhereStrip(quotesElsewhere)
                    }

                    if !store.activeQuotes.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(store.activeQuotes) { quote in
                                quoteCard(quote)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, store.activeContextChips.isEmpty ? 0 : 2)
                    }

                    if !store.activeContextChips.isEmpty {
                        contextChipsRow(store.activeContextChips)
                    }

                    DeckPromptEditor(
                        text: draftBinding,
                        measuredHeight: $editorHeight,
                        placeholder: placeholderText,
                        palette: palette,
                        minHeight: Self.editorMinHeight,
                        maxHeight: Self.editorMaxHeight,
                        focusRequestCount: focusRequestCount + localFocusRequests,
                        sendShortcut: store.sendShortcut,
                        onPasteAttachments: { pasteboard in
                            store.attachFromPasteboard(pasteboard)
                        },
                        onAcceptCompletion: {
                            guard let popover = activePopover else { return false }
                            acceptPopoverSelection(popover)
                            return true
                        },
                        onSubmit: {
                            if let popover = activePopover {
                                acceptPopoverSelection(popover)
                            } else {
                                store.sendComposerMessage()
                                historyIndex = nil
                            }
                        },
                        onArrowUp: {
                            if let popover = activePopover {
                                let count = popoverCount(popover)
                                if count > 0 {
                                    autocompleteIndex = (autocompleteIndex - 1 + count) % count
                                    return true
                                }
                            }
                            return navigateHistory(delta: -1)
                        },
                        onArrowDown: {
                            if let popover = activePopover {
                                let count = popoverCount(popover)
                                if count > 0 {
                                    autocompleteIndex = (autocompleteIndex + 1) % count
                                    return true
                                }
                            }
                            return navigateHistory(delta: 1)
                        },
                        onTab: {
                            if let popover = activePopover {
                                acceptPopoverSelection(popover)
                                return true
                            }
                            return false
                        },
                        onEscape: {
                            if store.modelPickerOpen {
                                store.modelPickerOpen = false
                                return true
                            }
                            if activePopover != nil {
                                if case .mention = activePopover {
                                    var updated = currentDraft
                                    updated.append(" ")
                                    store.setDraftText(updated, for: store.activeComposerKey)
                                } else {
                                    store.setDraftText("", for: store.activeComposerKey)
                                }
                                return true
                            }
                            if store.pendingAgentSwitch != nil {
                                store.cancelPendingAgentSwitch()
                                return true
                            }
                            if activity == .working {
                                store.interruptAgent()
                                return true
                            }
                            return false
                        }
                    )
                    .frame(height: editorHeight)
                    // Quoting is followed by writing the question about it.
                    .onChange(of: store.activeQuotes.count) { old, new in
                        if new > old { localFocusRequests &+= 1 }
                    }
                    .onChange(of: store.composerFocusRequest) { _, _ in
                        localFocusRequests &+= 1
                    }
                    // With the text view's 2 x 6 pt inset, text starts 16 pt in, as in t3code's `px-4 pt-4`.
                    .padding(.horizontal, 14)
                    .padding(.top, store.activeContextChips.isEmpty && store.activeQuotes.isEmpty ? 10 : 2)
                    .padding(.bottom, 2)

                    // Inner Bottom Controls Bar (Codex Desktop Parity)
                    composerBottomToolbar(activity: activity, hasSendableContent: hasSendableContent)
                        .deckArrowCursor()
                }
                .background(palette.composerBg, in: RoundedRectangle(cornerRadius: Self.cardCornerRadius))
                // t3code: a hairline outline and, in light mode only, `0 1px 2px rgb(0 0 0 / 5%)`.
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cardCornerRadius)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
                // Files and images dropped anywhere on the card (padding, chips, the bottom row
                // included) go to the editor; the drop target shows over the card only.
                .overlay {
                    DeckComposerDropZone(palette: palette, cornerRadius: Self.cardCornerRadius)
                        .accessibilityHidden(true)
                }
                .shadow(
                    color: .black.opacity(palette.isDark ? 0 : 0.05),
                    radius: 1,
                    y: 1
                )
                // 5. Inline `@` / `/` autocomplete, floating above the card. It is an overlay so the
                // composer keeps its height: growing it shrank the conversation, and the lazy
                // stack could be left showing an unbuilt (blank) region.
                .overlay(alignment: .top) {
                    if let popover = activePopover {
                        // A zero-height anchor on the card's top edge; the list grows up from it.
                        Color.clear
                            .frame(height: 0)
                            .overlay(alignment: .bottom) {
                                autocompletePopoverView(popover)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.bottom, 8)
                            }
                    }
                }

                // 7. Bottom Context Strip
                composerContextStrip
                    .deckArrowCursor()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .background(palette.canvasBg)
        }
    }

    // MARK: - Footer (t3code `data-chat-composer-footer`)

    /// `+` on the left; the model picker and the other controls sit on the right, beside the
    /// primary action, as in t3code's footer.
    @ViewBuilder
    private func composerBottomToolbar(activity: DeckActivityState, hasSendableContent: Bool) -> some View {
        let effectiveAgent = store.effectiveComposerAgent
        // A switch staged for the next prompt; a handoff when the conversation has something
        // to hand over (an empty one just starts the other agent: an ordinary send).
        let isSwitching = store.pendingAgentSwitch != nil
        let isHandoff = store.pendingAgentSwitchHandsOver
        let isAppServer = store.effectiveComposerIsAppServer

        HStack(spacing: 8) {
            composerAddMenu

            // Beside a wide side panel the row is narrow: the controls' words go first, then the
            // account's quota and the effort, and the model's name is cut last.
            DeckFittingRow(forms: ControlRoom.allCases, height: 28) { room, shown in
                composerControls(room, shown: shown, isSwitching: isSwitching, isAppServer: isAppServer)
            }

            // Primary actions: steer and stop while a turn runs, send otherwise.
            if activity == .working && !isSwitching {
                if store.isActiveThreadAppServer && hasSendableContent {
                    Button {
                        store.sendComposerMessage()
                        historyIndex = nil
                    } label: {
                        Image(systemName: "arrow.turn.up.right")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.primaryButtonFg)
                            .frame(width: 32, height: 32)
                            .background(palette.primaryButtonBg, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .deckHelp(store.sendShortcut.steerHelp)
                    .accessibilityLabel("追加引导")
                }

                Button {
                    store.interruptAgent()
                } label: {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.white)
                        .frame(width: 9, height: 9)
                        .frame(width: 32, height: 32)
                        .background(palette.red.opacity(0.9), in: Circle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .deckHelp("中断当前任务 (Esc)")
                .accessibilityLabel("中断")
            } else {
                Button {
                    store.sendComposerMessage()
                    historyIndex = nil
                } label: {
                    Image(systemName: isHandoff ? "arrow.triangle.2.circlepath" : "arrow.up")
                        .font(.system(size: isHandoff ? 12.5 : 13.5, weight: .semibold))
                        .foregroundStyle(hasSendableContent ? palette.primaryButtonFg : palette.fgTertiary)
                        .frame(width: 32, height: 32)
                        .background(
                            Circle().fill(
                                hasSendableContent
                                    ? (isHandoff ? palette.accent : palette.primaryButtonBg)
                                    : palette.fg.opacity(0.12)
                            )
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!hasSendableContent)
                .deckHelp(isHandoff ? store.sendShortcut.handoffSendHelp(agentName: effectiveAgent.shortName) : store.sendShortcut.sendButtonHelp)
                // Without a label VoiceOver reads the symbol's own name ("向上", "正在同步").
                .accessibilityLabel(isHandoff ? "切换至 \(effectiveAgent.shortName) 并发送" : "发送")
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    /// How much of the footer's controls there is room for.
    private enum ControlRoom: CaseIterable {
        /// All of them, with their words and numbers.
        case words
        /// The permission mode, Plan and the meters as their symbols alone.
        case symbols
        /// No quota and no effort either, and the model's name cut to what is left.
        case least
    }

    /// The controls beside the primary action: context, quota, model, permissions, Plan.
    private func composerControls(_ room: ControlRoom, shown: Bool, isSwitching: Bool, isAppServer: Bool) -> some View {
        HStack(spacing: 2) {
            // Context window meter (hidden during a pending handoff)
            if !isSwitching, let usage = store.activeTokenUsage {
                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .stroke(palette.borderStrong, lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: usage.fractionUsed ?? 0.25)
                            .stroke(
                                (usage.fractionUsed ?? 0) > 0.85 ? palette.amber : palette.accent,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 13, height: 13)

                    if room == .words {
                        Text(usage.percentLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgTertiary)
                            .monospacedDigit()
                    }
                }
                .fixedSize()
                .padding(.horizontal, 6)
                .frame(height: 28)
                .deckHelp(usage.detailSummary)
            }

            // Local account quota beside the context ring (hidden during pending handoff and for unsupported agents)
            if !isSwitching, room != .least {
                DeckComposerQuotaBadge(store: store, palette: palette, showsNumbers: room == .words)
            }

            // Model, agent and effort: one trigger, as t3code's model picker.
            DeckModelPickerTrigger(store: store, palette: palette, fits: room == .least)
                // The picker opens at this frame, wherever the composer is.
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("deck.root")) }) { frame in
                    if shown, store.modelPickerTriggerFrame != frame { store.modelPickerTriggerFrame = frame }
                }

            // Permissions: what the agent runs with, read back from it, and switched where it can be.
            permissionModeControl(room)

            if isAppServer {
                let planOn = store.effectiveComposerPlanMode
                Button {
                    store.toggleComposerPlanMode()
                } label: {
                    DeckComposerControl(palette: palette, isOn: planOn) {
                        HStack(spacing: 5) {
                            Image(systemName: "list.bullet.rectangle")
                                .font(.system(size: 11.5))
                            if room == .words {
                                Text("Plan")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(planOn ? palette.accent : palette.fgSecondary)
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .deckHelp(planOn ? "Plan 协作规划模式已开启（只规划不直接改动）" : "开启 Plan 协作规划模式")
                .accessibilityLabel("Plan")
            }
        }
    }

    /// t3code's "Ask anything. @ files, $ skills, / commands"; `/` only for agents with
    /// commands Deck can list.
    private var defaultPlaceholder: String {
        store.composerCommands.isEmpty
            ? "随便问点什么。@ 引用文件"
            : "随便问点什么。@ 引用文件，/ 使用命令"
    }

    private var placeholderText: String {
        let activity = store.activeComposerActivity
        if let pending = store.pendingAgentSwitch, store.pendingAgentSwitchHandsOver {
            // The agent at work is stopped by the switch: say so before the prompt goes.
            if activity == .working {
                return "发送后停止当前回复，在当前 Tab 切换至 \(pending.targetAgent.shortName)，之前的对话记录会保留"
            }
            return "发送后在当前 Tab 切换至 \(pending.targetAgent.shortName)，之前的对话记录会保留"
        }
        if store.hasActiveThread && activity == .working && store.isActiveThreadAppServer {
            return "输入补充指令可实时引导，Esc 中断"
        }
        return defaultPlaceholder
    }

    @ViewBuilder
    private func dockedAgentHandoffDivider(_ pending: DeckPendingAgentSwitch) -> some View {
        let sourceAgent = store.currentThreadAgentPreset
        let sourceLabel = store.currentThreadSourceModelLabel
        let targetLabel: String = {
            if let m = store.effectiveComposerSelectedModel { return m.displayName }
            if pending.targetAgent == .claude {
                return "Claude \(DeckClaudeModelOption.resolve(pending.targetModelID).displayName)"
            }
            return pending.targetAgent.shortName
        }()

        // Beside a wide side panel, without the lines and the words, the names cut to what is left.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
                handoffCapsule(pending, from: sourceAgent, sourceLabel: sourceLabel, targetLabel: targetLabel, fits: false)
                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
            }
            handoffCapsule(pending, from: sourceAgent, sourceLabel: sourceLabel, targetLabel: targetLabel, fits: true)
        }
        .padding(.vertical, 2)
    }

    private func handoffCapsule(_ pending: DeckPendingAgentSwitch, from sourceAgent: DeckAgentPreset, sourceLabel: String,
                                targetLabel: String, fits: Bool) -> some View {
        HStack(spacing: 6) {
            if !fits {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accent)

                Text("上下文交接")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgTertiary)
            }

            DeckProviderIcon(agent: sourceAgent, palette: palette, size: 13)
            Text(sourceLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DeckProviderStyle.tint(for: sourceAgent, palette: palette))
                .lineLimit(1)

            Image(systemName: "arrow.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.fgTertiary)

            DeckProviderIcon(agent: pending.targetAgent, palette: palette, size: 13)
            Text(targetLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DeckProviderStyle.tint(for: pending.targetAgent, palette: palette))
                .lineLimit(1)

            Text("·")
                .foregroundStyle(palette.fgTertiary)

            Button {
                store.togglePendingHandoffSummary()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: pending.carryContextSummary ? "checkmark.square.fill" : "square")
                        .font(.system(size: 10.5))
                        .foregroundStyle(pending.carryContextSummary ? palette.accent : palette.fgTertiary)
                    Text("携带摘要")
                        .font(.system(size: 10.8, weight: .medium))
                        .foregroundStyle(pending.carryContextSummary ? palette.fgSecondary : palette.fgTertiary)
                }
                .fixedSize()
            }
            .buttonStyle(.plain)

            Button {
                store.cancelPendingAgentSwitch()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .padding(3)
                    .background(palette.hoverBg, in: Circle())
            }
            .buttonStyle(.plain)
            .deckHelp("取消切换，继续使用当前 \(sourceAgent.shortName) 会话")
        }
        .fixedSize(horizontal: !fits, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(palette.cardBg, in: Capsule())
        .overlay(Capsule().stroke(palette.border, lineWidth: 1))
    }

    // MARK: - Docked Codex Desktop Cards (Plan, Approval, Ask User Input)

    @State private var planManualExpanded: Bool?

    @ViewBuilder
    private func dockedPlanChecklist(_ steps: [DeckPlanStep], forceCompactWhenGated: Bool) -> some View {
        let doneCount = steps.filter { $0.status == .completed }.count
        let expanded = planManualExpanded ?? !forceCompactWhenGated
        let currentStep = steps.first(where: { $0.status == .inProgress }) ?? steps.last

        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    planManualExpanded = !expanded
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "checklist")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.accent)
                    Text("执行计划")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fg)
                    Text("\(doneCount)/\(steps.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(palette.pillBg, in: Capsule())
                    if !expanded, let currentStep {
                        Text(currentStep.step)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.fgTertiary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(steps) { step in
                        HStack(spacing: 7) {
                            Group {
                                switch step.status {
                                case .completed:
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.green)
                                case .inProgress:
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.65)
                                case .pending:
                                    Circle()
                                        .stroke(palette.fgTertiary.opacity(0.6), lineWidth: 1.2)
                                        .frame(width: 10, height: 10)
                                }
                            }
                            .frame(width: 14, height: 14)

                            Text(step.step)
                                .font(.system(size: 12))
                                .foregroundStyle(step.status == .completed ? palette.fgTertiary : palette.fgSecondary)
                                .strikethrough(step.status == .completed, color: palette.fgTertiary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8.5)
        .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private func dockedAppServerApprovalCard(_ req: DeckAppServerApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.amber)
                Text("\(req.provider.displayName) · \(req.headline)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.amber)
                Spacer()
            }

            Text(req.detailText)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(palette.fg)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(palette.codeBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            if let reason = req.reasonText, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgSecondary)
            }

            HStack(spacing: 8) {
                Button {
                    store.respondToAppServerApproval(decision: "accept")
                } label: {
                    Text("允许一次")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.primaryButtonFg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(palette.primaryButtonBg, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    store.respondToAppServerApproval(decision: "acceptForSession")
                } label: {
                    Text("本会话允许")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.borderStrong, lineWidth: 1))
                }
                .buttonStyle(.plain)

                Button {
                    store.respondToAppServerApproval(decision: "decline")
                } label: {
                    Text("拒绝")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.red)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(palette.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.red.opacity(0.3), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(palette.amber)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.amber.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.3 : 0.06), radius: 10, y: 2)
    }

    /// The agent's own screen (its words, its options), answered with the keys it expects.
    @ViewBuilder
    private func dockedInterstitialCard(_ gate: DeckAgentInterstitial) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: gate.isToolPermission ? "exclamationmark.shield.fill" : interstitialIcon(gate.kind))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.amber)
                Text(gate.title.replacingOccurrences(of: "Agent", with: store.activeThreadAgentName))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.amber)
                Spacer()
            }

            if let heading = gate.heading, !heading.isEmpty {
                Text(heading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !gate.prompt.isEmpty {
                // What a request is about is a command, a path, a patch.
                Text(linkedPrompt(gate.prompt))
                    .font(gate.kind == .permission ? .system(size: 11.8, design: .monospaced) : .system(size: 12.3))
                    .foregroundStyle(palette.fg)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if let details = gate.details {
                HStack(spacing: 6) {
                    Text("详情")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgTertiary)
                    Text(details)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                }
            }

            // Side by side when they fit, else one per line (a dialog's options can be long).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { interstitialButtons(gate) }
                VStack(alignment: .leading, spacing: 6) { interstitialButtons(gate) }
            }

            Text(interstitialFootnote(gate))
                .font(.system(size: 10.5))
                .foregroundStyle(palette.fgTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(palette.amber)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.amber.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.3 : 0.06), radius: 10, y: 2)
    }

    @ViewBuilder
    private func interstitialButtons(_ gate: DeckAgentInterstitial) -> some View {
        ForEach(Array(gate.options.enumerated()), id: \.offset) { index, option in
            // A dialog in a session: its highlighted option, as on screen; none is safer.
            let primary = gate.isSessionDialog || gate.kind == .permission
                ? index == gate.highlighted
                : (gate.kind == .updateAvailable ? index == gate.skipUpdateIndex : option.role == .accept)
            let danger = option.role == .decline
            Button {
                store.chooseInterstitialOption(gate, index: index)
            } label: {
                Text(gate.buttonLabel(at: index))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(primary ? palette.primaryButtonFg : (danger ? palette.red : palette.fg))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(primary ? palette.primaryButtonBg : palette.pillBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(primary ? Color.clear : palette.borderStrong, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(gate.keys(toChoose: index) == nil)
            .deckHelp(option.label)
        }
    }

    private func interstitialIcon(_ kind: DeckAgentInterstitial.Kind) -> String {
        switch kind {
        case .updateAvailable: return "arrow.down.circle.fill"
        case .sessionPaused: return "pause.circle.fill"
        case .choiceDialog: return "list.number"
        case .folderTrust, .hooksReview, .permission: return "exclamationmark.shield.fill"
        }
    }

    private func interstitialFootnote(_ gate: DeckAgentInterstitial) -> String {
        switch gate.kind {
        case .updateAvailable: return "选项和终端里的一致，Fugue Agents 会替你按下对应的键。"
        case .sessionPaused, .choiceDialog: return "Fugue Agents 不会替你自动选择；点一下会在终端里选中同一项。"
        case .folderTrust, .hooksReview, .permission: return "这是安全确认，Fugue Agents 不会替你自动选择；选项和终端里的一致。"
        }
    }

    /// The dialog's text with its web addresses clickable.
    private func linkedPrompt(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        DeckMarkdownLinks.addLinks(to: &attributed, accent: palette.accent)
        return attributed
    }

    @ViewBuilder
    private func dockedLegacyApprovalBanner(_ approval: DeckApprovalPrompt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.amber)
                Text("等待授权确认")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.amber)
                Spacer()
            }

            Text(approval.message)
                .font(.system(size: 12.8, weight: .medium))
                .foregroundStyle(palette.fg)
                .fixedSize(horizontal: false, vertical: true)

            // Claude Code's numbered choices are long: one per line.
            let layout = approval.choices.count > 3
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                ForEach(approval.choices) { choice in
                    Button {
                        store.sendRawInput(choice.sequence)
                    } label: {
                        Text(choice.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(
                                choice.is_primary
                                    ? palette.primaryButtonFg
                                    : (choice.is_danger ? palette.red : palette.fg)
                            )
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(choice.is_primary ? palette.primaryButtonBg : palette.pillBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(choice.is_primary ? Color.clear : palette.borderStrong, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(palette.amber)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 8)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.amber.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.3 : 0.06), radius: 10, y: 2)
    }

    /// What goes with the prompt: attached images as thumbnails, then files and references as
    /// chips, each with a remove button. ⌘V, a drop or the + menu add them.
    private func contextChipsRow(_ chips: [DeckContextChip]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 6) {
                ForEach(chips) { chip in
                    if chip.kind == .image || chip.kind == .pastedImage {
                        DeckAttachmentImageChip(
                            chip: chip,
                            palette: palette,
                            onOpen: { store.showLightbox(chip.kind == .pastedImage ? .pasted(chip.id) : .file(chip.path)) },
                            onRemove: { store.removeContextChip(id: chip.id) }
                        )
                    } else {
                        contextChip(chip)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 4)
        }
    }

    private func contextChip(_ chip: DeckContextChip) -> some View {
        let isFolder = chip.path.hasSuffix("/")
        return HStack(spacing: 5) {
            Image(systemName: isFolder ? "folder" : (chip.kind == .file ? "doc" : "doc.text"))
                .font(.system(size: 10))
                .foregroundStyle(palette.accent)
            Text(chip.displayLabel)
                .font(.system(size: 11, weight: .medium, design: chip.isAttachment ? .default : .monospaced))
                .foregroundStyle(palette.fg)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
            Button {
                store.removeContextChip(id: chip.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除 \(chip.fileName)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.pillBg, in: Capsule())
        .overlay(Capsule().stroke(palette.border, lineWidth: 1))
        .deckHelp(chip.isAttachment && chip.kind != .pastedImage ? chip.path : "")
    }

    /// The system file picker for the + menu's 添加图片或文件….
    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "添加"
        panel.message = "选择要随消息发送的图片或文件"
        let cwd = store.effectiveComposerCwd
        if !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
            panel.directoryURL = URL(fileURLWithPath: cwd)
        }
        guard panel.runModal() == .OK else { return }
        store.attachFiles(panel.urls.map { DeckAttachments.chip(forFile: $0.path) })
    }

    // MARK: - Permission mode (approvals)

    /// The agent's permission mode, as the agent reports it, beside the model picker. Codex and
    /// TRAE take a mode with every turn; Claude Code switches with Shift+Tab, which Deck presses
    /// until its status line shows the mode picked. Other agents start from Deck with their bypass
    /// flag, and the control only says so.
    @ViewBuilder
    private func permissionModeControl(_ room: ControlRoom) -> some View {
        switch store.composerPermissionControl {
        case .appServerPerTurn:
            appServerPermissionMenu(room)
        case .claudeShiftTab:
            claudePermissionMenu(room)
        case .launchBypassOnly(let flags):
            permissionReadOnlyChip(
                room,
                symbol: "bolt.shield",
                label: "Bypass",
                tint: palette.amber,
                help: store.composerStartsAnAgent
                    ? "Fugue Agents 读不到也切换不了 \(store.effectiveComposerAgent.shortName) 运行中的权限模式，所以以 \(flags.joined(separator: " ")) 启动（跳过审批）。"
                    : "Fugue Agents 读不到也切换不了 \(store.currentThreadAgentPreset.shortName) 的权限模式。从 Fugue Agents 启动时带 \(flags.joined(separator: " "))（跳过审批）；它若在终端里请求确认，会显示为上方的确认卡片。"
            )
        case .none:
            EmptyView()
        }
    }

    private func permissionLabel(_ room: ControlRoom, symbol: String, text: String, tint: Color, busy: Bool = false) -> some View {
        DeckComposerControl(palette: palette) {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5))
                        .accessibilityLabel(text)
                        .accessibilityHidden(room == .words)
                }
                if room == .words {
                    Text(text)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(tint)
        }
    }

    private func permissionReadOnlyChip(_ room: ControlRoom, symbol: String, label: String, tint: Color, help: String) -> some View {
        permissionLabel(room, symbol: symbol, text: label, tint: tint)
            .fixedSize()
            .deckHelp(help)
    }

    /// Codex / TRAE: the mode the thread runs with (from its server); a different pick waits for
    /// the next turn, which carries it.
    private func appServerPermissionMenu(_ room: ControlRoom) -> some View {
        let picked = store.effectiveComposerAccessMode
        let actual = store.composerStartsAnAgent ? nil : store.activeAppServerPermissions
        let actualMode = actual?.accessMode
        let pending = actual != nil && actualMode != picked
        let text: String = {
            guard let actual else { return picked.shortLabel }
            let now = actual.accessMode?.shortLabel ?? "自定义"
            return pending ? "\(now) → \(picked.shortLabel)" : now
        }()
        let help: String = {
            var lines: [String] = []
            if let actual {
                lines.append("\(store.currentThreadAgentPreset.shortName) 当前：\(actual.accessMode?.label ?? "自定义")（\(actual.summary)）")
                if pending { lines.append("下一轮对话起改为「\(picked.label)」") }
            } else {
                lines.append("\(picked.label)：\(picked.subtitle)")
            }
            lines.append("每一轮都可以切换；审批请求会显示为输入框上方的卡片")
            return lines.joined(separator: "\n")
        }()
        return Menu {
            Section(actual.map { "当前：\($0.accessMode?.label ?? "自定义") · \($0.summary)" } ?? "权限模式（随下一轮生效）") {
                ForEach(DeckAccessMode.allCases) { mode in
                    Button {
                        store.selectComposerAccessMode(mode)
                    } label: {
                        if mode == picked {
                            Label("\(mode.label) — \(mode.subtitle)", systemImage: "checkmark")
                        } else {
                            Text("\(mode.label) — \(mode.subtitle)")
                        }
                    }
                }
            }
        } label: {
            permissionLabel(
                room,
                symbol: picked.sfSymbol,
                text: text,
                tint: (actualMode ?? picked) == .fullAccess || picked == .fullAccess ? palette.amber : palette.fgSecondary
            )
        }
        // A borderless-button menu draws its label in the control text colour, whatever the
        // label asks for: the amber of Bypass / Full Access and the grey of the other modes
        // were lost. A plain button-style menu draws the label as given.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .deckHelp(help)
    }

    /// Claude Code: in a running tab, the mode its status line shows, switched with Shift+Tab; for
    /// a Claude Code about to start, the mode it starts in.
    private func claudePermissionMenu(_ room: ControlRoom) -> some View {
        let starting = store.composerStartsAnAgent
        let shown: DeckClaudePermissionMode? = starting ? store.claudeLaunchPermissionMode : store.activeClaudePermissionMode
        let busy = store.isSwitchingActivePermissionMode
        let help: String = {
            if starting {
                return "Claude Code 将以 \(store.claudeLaunchPermissionMode.label) 启动（\(store.claudeLaunchPermissionMode.launchArguments.joined(separator: " "))），之后仍可随时切换"
            }
            guard let shown else {
                return "读不到 Claude Code 的权限模式（状态栏不在屏幕上，或它正显示对话框）"
            }
            return "Claude Code 当前：\(shown.label) — \(shown.subtitle)\n选一个模式，Fugue Agents 会在终端里按 Shift+Tab 直到状态栏显示它"
        }()
        return Menu {
            Section(starting ? "启动时的权限模式" : "切换 Claude Code 的权限模式（Shift+Tab）") {
                ForEach(starting ? store.claudeLaunchPermissionModes : DeckClaudePermissionMode.allCases) { mode in
                    Button {
                        if starting {
                            store.setClaudeLaunchPermissionMode(mode)
                        } else {
                            store.switchClaudePermissionMode(to: mode)
                        }
                    } label: {
                        if mode == shown {
                            Label("\(mode.label) — \(mode.subtitle)", systemImage: "checkmark")
                        } else {
                            Text("\(mode.label) — \(mode.subtitle)")
                        }
                    }
                }
            }
        } label: {
            permissionLabel(
                room,
                symbol: shown?.sfSymbol ?? "questionmark.circle",
                text: busy ? "切换中…" : (shown?.label ?? "模式未知"),
                tint: shown == .bypassPermissions ? palette.amber : palette.fgSecondary,
                busy: busy
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(busy || (!starting && shown == nil))
        .deckHelp(help)
    }

    /// The + button left of the toolbar's spacer: everything that adds to a message, like the
    /// "add context" button of Cursor or Copilot. Typing `@` or `/` opens the same lists.
    private var composerAddMenu: some View {
        let changed = store.composerChangedPaths
        let hasCommands = !store.composerCommands.isEmpty
        let draftIsEmpty = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return DeckComposerControl(palette: palette, square: true) {
            Menu {
                Button {
                    startMention()
                } label: {
                    Label("引用文件或文件夹…", systemImage: "at")
                }
                Button {
                    pickAttachments()
                } label: {
                    Label("添加图片或文件…", systemImage: "paperclip")
                }
                .disabled(!store.composerTakesAttachments)
                if !changed.isEmpty {
                    Menu {
                        Button("全部引用（\(changed.count) 个）") {
                            for path in changed { store.attachContextChip(path: path) }
                        }
                        Divider()
                        ForEach(changed.prefix(40), id: \.self) { path in
                            Button(path) { store.attachContextChip(path: path) }
                        }
                    } label: {
                        Label("本次改动的文件", systemImage: "plusminus")
                    }
                }
                if hasCommands {
                    Divider()
                    Button {
                        store.setDraftText("/", for: store.activeComposerKey)
                        localFocusRequests &+= 1
                    } label: {
                        Label(draftIsEmpty ? "命令…" : "命令…（先清空输入框）", systemImage: "slash.circle")
                    }
                    .disabled(!draftIsEmpty)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(palette.fgSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("添加文件或上下文")
        }
        // A menu draws its label without a background, so the hover fill is around the menu.
        .deckHelp(hasCommands ? "引用文件、改动或使用命令（也可直接输入 @ 或 /）" : "引用文件或改动（也可直接输入 @）")
    }

    /// Puts `@` at the end of the draft and the caret after it, which opens the file list.
    private func startMention() {
        var text = currentDraft
        if let last = text.last, !last.isWhitespace { text.append(" ") }
        text.append("@")
        store.setDraftText(text, for: store.activeComposerKey)
        localFocusRequests &+= 1
    }

    private static let popoverRowHeight: CGFloat = 30
    private static let popoverVisibleRows = 8

    @ViewBuilder
    private func autocompletePopoverView(_ mode: PopoverMode) -> some View {
        let count = popoverCount(mode)
        let active = count == 0 ? 0 : autocompleteIndex % count
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: count > Self.popoverVisibleRows) {
                VStack(alignment: .leading, spacing: 0) {
                    switch mode {
                    case .slash(_, let items):
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, cmd in
                            Button {
                                applySlashCommand(cmd)
                            } label: {
                                slashRow(cmd, active: idx == active)
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                        }
                    case .mention(_, let entries, let changed):
                        ForEach(Array(entries.enumerated()), id: \.element.path) { idx, entry in
                            Button {
                                applyMention(entry)
                            } label: {
                                mentionRow(entry, changed: changed.contains(entry.path), active: idx == active)
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                        }
                    }
                }
            }
            .frame(height: Self.popoverRowHeight * CGFloat(min(count, Self.popoverVisibleRows)))
            .onChange(of: active) { _, row in
                proxy.scrollTo(row)
            }
        }
        .padding(6)
        .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.borderStrong, lineWidth: 1))
        .shadow(color: .black.opacity(palette.isDark ? 0.45 : 0.12), radius: 14, y: 4)
    }

    private func slashRow(_ cmd: DeckComposerCommand, active: Bool) -> some View {
        HStack(spacing: 8) {
            Text(cmd.trigger)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fg)
                .lineLimit(1)
                .layoutPriority(2)
            if let hint = cmd.argumentHint {
                Text(hint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Text(cmd.description)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Text(cmd.source.label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.fgTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(palette.pillBg, in: Capsule())
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: Self.popoverRowHeight)
        .background(RoundedRectangle(cornerRadius: 7).fill(active ? palette.selectedBg : Color.clear))
        .contentShape(Rectangle())
    }

    private func mentionRow(_ entry: DeckMentionEntry, changed: Bool, active: Bool) -> some View {
        let trimmed = entry.isDirectory ? String(entry.path.dropLast()) : entry.path
        let name = (trimmed as NSString).lastPathComponent + (entry.isDirectory ? "/" : "")
        let folder = (trimmed as NSString).deletingLastPathComponent
        return HStack(spacing: 8) {
            Image(systemName: entry.isDirectory ? "folder" : "doc.text")
                .font(.system(size: 11.5))
                .foregroundStyle(entry.isDirectory ? palette.fgSecondary : palette.accent)
                .frame(width: 16)
            Text(name)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fg)
                .lineLimit(1)
                .layoutPriority(1)
            Text(folder)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.fgTertiary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 8)
            if changed {
                Text("已改动")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.amber)
                    .fixedSize()
            }
            if active {
                DeckKeyCap("Tab", palette: palette)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: Self.popoverRowHeight)
        .background(RoundedRectangle(cornerRadius: 7).fill(active ? palette.selectedBg : Color.clear))
        .contentShape(Rectangle())
    }

    /// The host is named only when a remote server is set up: on this Mac alone it says nothing.
    private var showsHostLabel: Bool {
        store.hosts.contains { !$0.config.isLocal }
    }

    @ViewBuilder
    private var composerContextStrip: some View {
        HStack(spacing: 10) {
            if !store.hasActiveThread {
                // Draft / Hero Mode: interactive Host & Workspace Directory pickers
                let connectedHosts = store.hosts.filter(\.isConnected)
                let curHostName = store.hosts.first(where: { $0.id == store.effectiveComposerHostID })?.config.name ?? "Local Mac"
                if connectedHosts.count > 1 {
                    Menu {
                        ForEach(connectedHosts) { host in
                            Button {
                                store.updateDraftHost(host.id)
                            } label: {
                                if host.id == store.effectiveComposerHostID {
                                    Label(host.config.name, systemImage: "checkmark")
                                } else {
                                    Label(host.config.name, systemImage: host.config.isLocal ? "laptopcomputer" : "server.rack")
                                }
                            }
                        }
                    } label: {
                        Label(curHostName, systemImage: store.effectiveComposerIsLocal ? "laptopcomputer" : "server.rack")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else if showsHostLabel {
                    HStack(spacing: 4) {
                        Image(systemName: store.effectiveComposerIsLocal ? "laptopcomputer" : "server.rack")
                            .font(.system(size: 10))
                        Text(curHostName)
                    }
                    .foregroundStyle(palette.fgTertiary)
                }

                // Only the composer's host's folders: a remote host never offers this Mac's.
                let folderHostID = store.effectiveComposerHostID
                Menu {
                    ForEach(store.newSessionFolders(hostID: folderHostID), id: \.self) { dir in
                        Button {
                            store.updateDraftCwd(dir)
                        } label: {
                            if dir == store.effectiveComposerCwd {
                                Label(store.abbreviatedPath(dir, hostID: folderHostID), systemImage: "checkmark")
                            } else {
                                Label(store.abbreviatedPath(dir, hostID: folderHostID), systemImage: "folder")
                            }
                        }
                    }
                    Divider()
                    if store.effectiveComposerIsLocal {
                        Button("选择其他文件夹…") {
                            chooseLocalDirectory()
                        }
                    } else {
                        Button("输入路径…") {
                            store.openPathInput(hostID: folderHostID)
                        }
                    }
                } label: {
                    Label(store.abbreviatedPath(store.effectiveComposerCwd, hostID: folderHostID), systemImage: "folder")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .deckHelp("选择新对话的工作目录")

                Spacer()
            } else {
                if showsHostLabel {
                    HStack(spacing: 4) {
                        Image(systemName: store.activeThreadIsLocal ? "laptopcomputer" : "server.rack")
                            .font(.system(size: 10))
                        Text(store.isActiveThreadAppServer ? "Local Mac · \(store.activeThreadAgentName)" : (store.selectedHost?.config.name ?? "Local Mac"))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.fgTertiary)
                }

                let cwd = store.activeThreadCwd
                if !cwd.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cwd, forType: .string)
                        store.showToast("已复制目录路径")
                    } label: {
                        Text(store.abbreviatedPath(cwd, hostID: store.effectiveComposerHostID))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .deckHelp("点击复制：\(cwd)")
                }

                Spacer()

                let branch = store.activeGitStatus.branch.isEmpty
                    ? (store.selectedAppServerThread?.gitBranch ?? "")
                    : store.activeGitStatus.branch
                if !branch.isEmpty {
                    Button {
                        store.inspectorVisible = true
                        store.inspectorTab = .changes
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 9.5))
                            Text(branch)
                                .lineLimit(1)
                            if !store.totalDiffStat.isEmpty {
                                DeckDiffStatPill(stat: store.totalDiffStat, palette: palette, compact: true)
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                    }
                    .buttonStyle(.plain)
                }

            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 8)
    }

    private func chooseLocalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "设为工作目录"
        if panel.runModal() == .OK, let url = panel.url {
            store.updateDraftCwd(url.path)
        }
    }

    private func popoverCount(_ mode: PopoverMode) -> Int {
        switch mode {
        case .slash(_, let items): return items.count
        case .mention(_, let entries, _): return entries.count
        }
    }

    private func acceptPopoverSelection(_ mode: PopoverMode) {
        switch mode {
        case .slash(_, let items):
            guard !items.isEmpty else { return }
            applySlashCommand(items[autocompleteIndex % items.count])
        case .mention(_, let entries, _):
            guard !entries.isEmpty else { return }
            applyMention(entries[autocompleteIndex % entries.count])
        }
    }

    /// A command for the agent goes into the draft, ready to send (or to take its arguments);
    /// one Deck carries out runs at once.
    private func applySlashCommand(_ cmd: DeckComposerCommand) {
        autocompleteIndex = 0
        if cmd.action == .insert {
            store.setDraftText(cmd.insertionText, for: store.activeComposerKey)
        } else {
            store.runComposerCommand(cmd)
        }
    }

    private func applyMention(_ entry: DeckMentionEntry) {
        var text = currentDraft
        if let atRange = text.range(of: "@", options: .backwards) {
            text.removeSubrange(atRange.lowerBound..<text.endIndex)
        }
        autocompleteIndex = 0
        store.setDraftText(text, for: store.activeComposerKey)
        store.attachContextChip(path: entry.path)
    }

    private func navigateHistory(delta: Int) -> Bool {
        let key = store.activeComposerKey
        let hist = store.promptHistory(for: key)
        guard !hist.isEmpty else { return false }

        if delta < 0 {
            if let idx = historyIndex {
                guard idx > 0 else { return false }
                let next = idx - 1
                historyIndex = next
                store.setDraftText(hist[next], for: key)
                return true
            } else {
                stashedDraftBeforeHistory = currentDraft
                let next = hist.count - 1
                historyIndex = next
                store.setDraftText(hist[next], for: key)
                return true
            }
        } else {
            guard let idx = historyIndex else { return false }
            if idx + 1 < hist.count {
                let next = idx + 1
                historyIndex = next
                store.setDraftText(hist[next], for: key)
            } else {
                historyIndex = nil
                store.setDraftText(stashedDraftBeforeHistory, for: key)
            }
            return true
        }
    }
}

// MARK: - Codex Desktop Ask-User-Input Card

struct DeckUserInputCard: View {
    let request: DeckAppServerUserInputRequest
    let palette: DeckPalette
    var sendShortcut: DeckSendShortcut = .enter
    let onSubmit: ([String: [String]]) -> Void

    @State private var selectedLabels: [String: String] = [:]
    @State private var customText: [String: String] = [:]

    private func typed(_ id: String) -> String {
        (customText[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Each question's answer: what was typed, else the option picked (the first one when none
    /// was), else "ok".
    private func submit() {
        var result: [String: [String]] = [:]
        for q in request.questions {
            let custom = typed(q.id)
            if !custom.isEmpty {
                result[q.id] = [custom]
            } else if let chosen = selectedLabels[q.id] ?? q.options.first?.label {
                result[q.id] = [chosen]
            } else {
                result[q.id] = ["ok"]
            }
        }
        onSubmit(result)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(request.questions) { q in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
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
                    }

                    ForEach(q.options) { opt in
                        let chosen = (selectedLabels[q.id] ?? q.options.first?.label) == opt.label
                        Button {
                            selectedLabels[q.id] = opt.label
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(chosen ? palette.accent : palette.fgTertiary)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(opt.label)
                                        .font(.system(size: 12.2, weight: .medium))
                                        .foregroundStyle(palette.fg)
                                    if !opt.description.isEmpty {
                                        Text(opt.description)
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgTertiary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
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

                    if q.isOther || q.options.isEmpty {
                        DeckTextField(
                            "或者输入自定义回复…",
                            text: Binding(
                                get: { customText[q.id] ?? "" },
                                set: { customText[q.id] = $0 }
                            ),
                            palette: palette,
                            sendShortcut: sendShortcut,
                            // Return / ⌘+Return sends what was typed according to sendShortcut; an empty field is not an answer.
                            onSubmit: { if !typed(q.id).isEmpty { submit() } }
                        )
                    }
                }
            }

            HStack {
                Spacer()
                Button {
                    submit()
                } label: {
                    Text("提交回复")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.primaryButtonFg)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6.5)
                        .background(palette.primaryButtonBg, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .deckHelp(sendShortcut.questionSubmitHelp(title: "提交回复"))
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
}

// MARK: - t3code composer controls

/// t3code's `ComposerControl`: 28 pt tall, no fill until hovered, filled while on.
struct DeckComposerControl<Content: View>: View {
    let palette: DeckPalette
    var isOn: Bool = false
    /// 28 x 28, for an icon alone (t3code's `size="icon-sm"`).
    var square: Bool = false
    let content: Content
    @State private var hovered = false

    init(palette: DeckPalette, isOn: Bool = false, square: Bool = false, @ViewBuilder content: () -> Content) {
        self.palette = palette
        self.isOn = isOn
        self.square = square
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, square ? 0 : 8)
            .frame(width: square ? 28 : nil, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isOn ? palette.selectedBg : (hovered ? palette.hoverBg : Color.clear))
            )
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
