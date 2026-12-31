import AppKit
import SwiftUI

/// Editorial T3 Code / Codex Desktop Conversation Timeline:
/// - Unified support for both App-Server threads (`Codex` / `TRAE`) and Fugue Server PTY threads
/// - Borderless editorial prose + rich Markdown code blocks/tables + expandable WorkLog
/// - Hero Empty State with 1-click Agent Launch Cards + Recent App-Server Threads
public struct DeckConversationView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onQuickLaunch: (DeckAgentPreset) -> Void
    let onOpenCommandPalette: () -> Void
    let onAddRemoteHost: () -> Void

    /// Not view state: filled while the body runs, never read to decide what to draw.
    @State private var segmentCache = DeckTurnSegmentCache()
    /// The one conversation row whose text can be selected: the row the pointer is over, or was
    /// over last, which is where a drag-selection starts. SwiftUI backs every selectable `Text`
    /// with an AppKit overlay view; selectable everywhere, each built row carried dozens of them,
    /// and the lazy stack updated all of them on every pass.
    @State private var selectableRowID: String?
    /// Selection across the paragraphs and messages of the conversation (the message texts; tool
    /// output and commands still select one text at a time, on the row under the pointer).
    @State private var messageSelection = DeckMessageSelection()
    @State private var isNearBottom: Bool = true
    @State private var isEditingRemoteCwd: Bool = false
    @State private var remoteCwdDraft: String = ""
    @StateObject private var scrollBridge = DeckConversationScrollBridge()
    /// The conversation whose scroll view has been placed and is shown.
    /// Which conversation is shown (the others are covered while they are placed). Read only by
    /// the cover: showing a conversation re-evaluated the whole conversation when this was view
    /// state, and the lazy stack then built more rows and grew by thousands of points on screen.
    @State private var reveal = DeckConversationReveal()
    @State private var revealFallback: Task<Void, Never>?
    /// The folder image paths in the rows are relative to; set here, outside the body, so the
    /// conversation does not re-render for what `activeThreadCwd` reads.
    @State private var imageContext = DeckImageContext()

    private var conversationIdentity: String {
        if let pendingTab = store.activePendingTab { return "pending:\(pendingTab.id)" }
        return store.activeThreadKey ?? "none"
    }

    /// Bumped to build and measure the conversation's rows afresh, placed at the latest message
    /// (`DeckConversationScrollBridge.onRebuildNeeded`). The list's scroll view stays.
    @State private var rebuildGeneration = 0

    /// Builds the rows afresh, as the bridge can ask; for tests.
    static let rebuildForTesting = Notification.Name("DeckConversationView.rebuildForTesting")

    /// What the cover waits for: the conversation, and which build of its rows.
    private var scrollViewIdentity: String {
        "\(conversationIdentity)#\(rebuildGeneration)"
    }

    private var transcriptSignature: DeckTranscriptContentSignature {
        DeckTranscriptContentSignature(transcript: store.activeTranscript)
    }

    public init(
        store: DeckStore,
        palette: DeckPalette,
        onQuickLaunch: @escaping (DeckAgentPreset) -> Void = { _ in },
        onOpenCommandPalette: @escaping () -> Void = {},
        onAddRemoteHost: @escaping () -> Void = {}
    ) {
        self.store = store
        self.palette = palette
        self.onQuickLaunch = onQuickLaunch
        self.onOpenCommandPalette = onOpenCommandPalette
        self.onAddRemoteHost = onAddRemoteHost
    }

    private func configureScrollBridgeCallbacks() {
        scrollBridge.currentStoreState = { [weak store] in
            guard let store else {
                return (nil, false, .empty)
            }
            let tr = store.activeTranscript
            return (store.activeThreadKey, tr != nil, DeckTranscriptContentSignature(transcript: tr))
        }
        scrollBridge.onNearBottomChanged = { near in
            if near != isNearBottom {
                isNearBottom = near
            }
        }
        scrollBridge.onBookmarkUpdated = { [weak store] key, bookmark in
            store?.saveScrollBookmark(bookmark, for: key)
        }
        scrollBridge.onInitialPlacement = {
            revealConversation()
        }
        scrollBridge.onRebuildNeeded = {
            rebuildGeneration &+= 1
        }
    }

    private func updateImageContext() {
        imageContext.update(cwd: store.activeThreadCwd, isLocal: store.activePendingTab != nil || store.activeThreadIsLocal)
    }

    private func revealConversation() {
        if reveal.revealed != scrollViewIdentity {
            DeckScrollTrace.log("reveal \(scrollViewIdentity) \(scrollBridge.traceMetrics())")
            reveal.revealed = scrollViewIdentity
            reveal.revealedWhileLoading = store.activeTranscript == nil
        }
    }

    /// Shows the conversation even if no placement comes: at once when there is nothing to
    /// place (the new-tab picker, an empty conversation), otherwise after a limit. A transcript
    /// still loading (a terminal tab right after the switch) is not "nothing to place": shown
    /// then, the conversation scrolled into place before the reader's eyes when it arrived.
    /// The limit counts again from when the transcript arrives: counted from the switch, a read
    /// that took most of it (a launch, a large log) had the fallback show the conversation in
    /// the middle of its placement, away from its end, and over rows not built yet.
    private func scheduleRevealFallback() {
        if store.activePendingTab != nil || store.activeThreadKey == nil
            || (store.activeTranscript.map { $0.turns.isEmpty } ?? false) {
            revealConversation()
            return
        }
        revealFallback?.cancel()
        let identity = scrollViewIdentity
        revealFallback = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled, scrollViewIdentity == identity, reveal.revealed != identity {
                DeckScrollTrace.log("reveal fallback")
                // Not over empty space at least: back onto the rows at the end.
                scrollBridge.prepareForFallbackReveal()
                revealConversation()
            }
        }
    }

    /// The room a legacy scroll bar takes when the system shows one.
    private static let scrollBarGutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)

    /// The width the rows are laid out at. It follows the column once the column has stopped
    /// changing: re-wrapping on every frame of a panel drag measures every row on screen again
    /// each frame. While the width changes, the rows keep their wrapping (clipped, or with room
    /// to spare) and re-wrap once it settles.
    @State private var settledColumnWidth: CGFloat = 0
    @State private var columnWidthSettle: Task<Void, Never>?
    static let columnWidthSettleDelay: UInt64 = 150_000_000

    public var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            conversation(columnWidth: settledColumnWidth > 0 ? settledColumnWidth : width)
                .onAppear { settledColumnWidth = width }
                .onChange(of: width) { _, newWidth in
                    columnWidthSettle?.cancel()
                    guard settledColumnWidth > 0 else {
                        settledColumnWidth = newWidth
                        return
                    }
                    columnWidthSettle = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: Self.columnWidthSettleDelay)
                        guard !Task.isCancelled else { return }
                        settledColumnWidth = newWidth
                    }
                }
        }
    }

    /// The rows report the pointer themselves: SwiftUI gives a hover to the innermost handler
    /// only, and each row already has one (it shows the row's Quote and Copy).
    private func makeSelectable(_ rowID: String) {
        if selectableRowID != rowID { selectableRowID = rowID }
    }

    private func rowPlacement(_ rowID: String) -> DeckRowPlacement {
        let bridge = scrollBridge
        return DeckRowPlacement(rowID: rowID) { id, collapsing, fold, opensAt in
            bridge.keepRowInPlace(id, collapsing: collapsing, fold: fold, opensAt: opensAt)
        }
    }

    /// 引用: the part of the message that is selected, or all of it.
    /// `conversationAgent` held the conversation; `fromEarlierAgent` for the record an earlier
    /// agent left in the thread before an agent switch.
    private func quote(_ message: String, author: String, conversationAgent: String? = nil, fromEarlierAgent: Bool = false) {
        // The conversation's own selection first (it spans paragraphs and messages), then a
        // selection in a tool's text.
        let excerpt = messageSelection.selectedText()
            .flatMap { DeckTextSelection.isPart($0, of: message) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            ?? DeckTextSelection.selectedText(within: message)
        store.addQuote(
            excerpt ?? message,
            author: author,
            isExcerpt: excerpt != nil,
            conversationAgent: conversationAgent,
            fromEarlierAgent: fromEarlierAgent
        )
    }

    /// Where a row's texts register with the selection. The list says where the row is among the
    /// rows and which message it is part of (`DeckMessageSelection.rowOrder`): both can change
    /// while the row itself stays as it is, and is not built again.
    private func selectionScope(rowID: String) -> DeckMessageSelectionScope {
        DeckMessageSelectionScope(selection: messageSelection, order: 0, messageID: rowID, path: rowID)
    }

    private func conversationRow(_ row: DeckConversationRow, agentName: String,
                                 editOffer: DeckPromptEditOffer? = nil,
                                 queuedButtons: DeckQueuedPromptButtons? = nil) -> some View {
        Group {
            switch row.content {
            case .turn(let turn):
                DeckTimelineTurnRow(
                    turn: turn,
                    agentName: agentName,
                    isWorkingLastTurn: false,
                    palette: palette,
                    onQuote: { txt in
                        quote(txt, author: turn.kind == .user ? "你" : agentName, conversationAgent: agentName)
                    },
                    onPointerEnter: { makeSelectable(row.id) },
                    isPending: turn.id.hasPrefix("deck-pending-"),
                    editOffer: editOffer,
                    onEdit: { store.editPendingPrompt(id: turn.id) },
                    queuedButtons: queuedButtons,
                    onSendNow: { store.sendQueuedPromptNow(id: turn.id) }
                )
                .equatable()
            case .assistant(let chunk):
                DeckAssistantChunkRow(
                    chunk: chunk,
                    agentName: agentName,
                    palette: palette,
                    onQuote: { txt in
                        quote(txt, author: agentName, conversationAgent: agentName)
                    },
                    onPointerEnter: { makeSelectable(row.id) }
                )
                .equatable()
            }
        }
        // Rows of one turn sit 10 pt apart, turns 20 pt. The 10 pt belong to the lower row, so
        // the rows of a turn touch: whatever point of a turn is at the viewport top, some row of
        // it spans it, which the saved position relies on.
        .padding(.top, row.continuesTurn ? 10 : 0)
        .environment(\.deckTextSelectable, selectableRowID == row.id)
        .environment(\.deckMessageSelectionScope, selectionScope(rowID: row.id))
        .environment(\.deckRowPlacement, rowPlacement(row.id))
        .background(DeckTurnAnchor(turnID: row.id).allowsHitTesting(false))
    }

    /// What a conversation row's view is made from: the same values build the same view.
    private struct RowPayload {
        let row: DeckConversationRow
        let agentName: String
        let selectable: Bool
        let isDark: Bool
        /// 编辑 under a prompt that has not gone yet.
        var editOffer: DeckPromptEditOffer? = nil
        /// 编辑 and 立即发送 under a prompt waiting behind the agent's step.
        var queuedButtons: DeckQueuedPromptButtons? = nil
    }

    /// A row shown again on every update (empty states, the working strip): small, and what it
    /// shows depends on more than the transcript.
    private func volatileItem(_ id: String, gapAbove: CGFloat = 20, estimate: CGFloat = 200, _ view: @escaping () -> AnyView) -> DeckConversationListView.Item {
        DeckConversationListView.Item(id: id, gapAbove: gapAbove, estimate: { _ in estimate }, view: view)
    }

    /// The conversation's rows, top to bottom: the history earlier agents left, the button for
    /// earlier turns, the rows, and the end (the working strip and the bottom margin).
    private func listItems() -> [DeckConversationListView.Item] {
        var items: [DeckConversationListView.Item] = []
        let liveTranscript = store.activePendingTab == nil ? store.activeTranscript : nil
        let effectiveActivity = liveTranscript.map {
            (store.activeThreadKey.flatMap { store.threadActivityByKey[$0] }) ?? $0.activity
        } ?? .idle
        let carried = store.activePendingTab == nil ? store.activeCarriedSegments : []
        if !carried.isEmpty {
            items += carriedItems(carried)
        }
        if let pendingTab = store.activePendingTab {
            items.append(volatileItem("pending-tab", estimate: 600) { AnyView(self.newTabAgentPickerView(pendingTab)) })
        } else if let transcript = liveTranscript {
            // Prompts sent but not yet in the agent's log show even in a conversation that has
            // none of its own yet (a new session, right after `/clear`).
            // With them, the prompt sent while its agent is still being started in this tab.
            let undelivered = store.activeThreadKey.map { store.undeliveredPrompts(for: $0, in: transcript) } ?? []
            let editOffers = store.activeThreadKey.map { store.promptEditOffers(threadKey: $0, waiting: undelivered) } ?? [:]
            let queuedButtons = store.activeThreadKey.map {
                store.queuedPromptButtons(threadKey: $0, waiting: undelivered, turns: transcript.turns, editOffers: editOffers)
            } ?? [:]
            let pendingTurns = undelivered.map(\.turn) + (store.shownOutgoingTurn.map { [$0] } ?? [])
            if transcript.turns.isEmpty && pendingTurns.isEmpty {
                // After an agent switch the earlier conversation fills the view; no empty hero.
                if !carried.isEmpty {
                    // Nothing more.
                } else if store.isActiveThreadAppServer {
                    items.append(volatileItem("empty-app-server", estimate: 260) { AnyView(self.emptyAppServerThreadState) })
                } else if transcript.source.hasPrefix("track_a") {
                    // The agent's own log, with nothing in it yet: a new conversation, not the
                    // terminal screen (its banner, hook notices, status line).
                    // Another agent picked for it: the page is that agent's new conversation.
                    let name = store.pendingAgentSwitch?.targetAgent.shortName ?? transcript.agent_name
                    items.append(volatileItem("empty-agent", estimate: 260) { AnyView(self.emptyAgentConversationState(agentName: name)) })
                } else {
                    let tail = transcript.viewport_tail
                    items.append(volatileItem("terminal-preview", estimate: 300) { AnyView(self.emptyTerminalPreview(tail)) })
                }
            } else {
                let rows = DeckConversationRow.rows(
                    for: transcript.turns,
                    lastTurnIsWorking: effectiveActivity == .working,
                    cache: segmentCache
                ) + DeckConversationRow.rows(for: pendingTurns, lastTurnIsWorking: false, cache: nil)
                if store.activeConversationHasEarlierTurns {
                    let loading = store.isLoadingEarlierTurns
                    let firstTurnID = transcript.turns.first?.id
                    items.append(DeckConversationListView.Item(
                        id: "conversation-earlier", estimate: { _ in 26 },
                        sameContent: { ($0.payload as? Bool) != nil }, sameView: { ($0.payload as? Bool) == loading },
                        payload: loading
                    ) {
                        AnyView(DeckEarlierTurnsButton(loading: loading, palette: self.palette) {
                            self.scrollBridge.prepareForEarlierTurns(firstTurnID: firstTurnID)
                            Task { await self.store.loadEarlierTurns() }
                        })
                    })
                }
                let agentName = transcript.agent_name
                let isDark = palette.isDark
                for row in rows {
                    var editOffer: DeckPromptEditOffer?
                    var buttons: DeckQueuedPromptButtons?
                    if case .turn(let turn) = row.content, turn.kind == .user {
                        editOffer = editOffers[turn.id]
                        buttons = queuedButtons[turn.id]
                    }
                    let payload = RowPayload(row: row, agentName: agentName, selectable: selectableRowID == row.id,
                                             isDark: isDark, editOffer: editOffer, queuedButtons: buttons)
                    items.append(DeckConversationListView.Item(
                        id: row.id,
                        gapAbove: row.continuesTurn ? 0 : 20,
                        estimate: { row.estimatedHeight(width: $0) },
                        sameContent: { other in
                            guard let o = other.payload as? RowPayload else { return false }
                            return o.agentName == agentName && o.isDark == isDark && o.row.showsTheSame(as: row)
                        },
                        sameView: { other in
                            guard let o = other.payload as? RowPayload else { return false }
                            return o.selectable == payload.selectable && o.agentName == agentName
                                && o.isDark == isDark && o.editOffer == payload.editOffer
                                && o.queuedButtons == payload.queuedButtons && o.row.showsTheSame(as: row)
                        },
                        payload: payload,
                        messageID: row.turnID
                    ) {
                        AnyView(self.conversationRow(row, agentName: agentName, editOffer: payload.editOffer,
                                                     queuedButtons: payload.queuedButtons))
                    })
                }
            }
        } else if !store.hasActiveThread, let outgoing = store.shownOutgoingTurn {
            // The prompt a new conversation was started with, while its agent is being started.
            let agentName = store.effectiveComposerAgent.shortName
            for row in DeckConversationRow.rows(for: [outgoing], lastTurnIsWorking: false, cache: nil) {
                items.append(volatileItem(row.id, gapAbove: row.continuesTurn ? 0 : 20, estimate: 80) {
                    AnyView(self.conversationRow(row, agentName: agentName))
                })
            }
            items.append(volatileItem("starting-agent", gapAbove: 14, estimate: 24) {
                AnyView(
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在启动 \(agentName)…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(self.palette.fgSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                )
            })
        } else if !store.hasActiveThread {
            items.append(volatileItem("empty-no-selection", estimate: 500) { AnyView(self.emptyNoSelectionState) })
        } else {
            let top: CGFloat = carried.isEmpty ? 56 : 8
            items.append(volatileItem("loading", estimate: 80) {
                AnyView(
                    HStack(spacing: 9) {
                        ProgressView().controlSize(.small)
                        Text("正在同步线程上下文…")
                            .font(.system(size: 13))
                            .foregroundStyle(self.palette.fgSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, top)
                )
            })
        }

        // The end of the conversation: the working strip and what runs in the background (said
        // apart from the agent working: Claude Code waiting on its subagents is not "思考中",
        // and they can be opened), then the bottom margin.
        items.append(volatileItem("conversation-bottom", estimate: 23) {
            AnyView(self.conversationEnd(liveTranscript: liveTranscript, effectiveActivity: effectiveActivity))
        })
        return items
    }

    private func conversationEnd(liveTranscript: DeckStructuredTranscript?, effectiveActivity: DeckActivityState) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let background = liveTranscript == nil ? nil : store.activeBackgroundWork
            // Said instead of "思考中" while Claude works; a retry line left on screen after the
            // turn says nothing.
            let apiRetry = liveTranscript == nil || effectiveActivity != .working ? nil : store.activeThreadAPIRetry
            // The tab counts as working while shells its agent left behind run on after its turn;
            // the agent is not, unless it is taking up a prompt (as the composer has it).
            let turnEnded = background?.phase == .turnEnded && store.activeComposerActivity != .working
            if let transcript = liveTranscript,
               (effectiveActivity == .working && !turnEnded) || store.isActiveThreadCompacting {
                if let background, background.phase == .waitingForAgents, !store.isActiveThreadCompacting, apiRetry == nil {
                    backgroundWorkStrip(background, agentName: transcript.agent_name)
                } else {
                    liveWorkingStrip(apiRetry: apiRetry)
                    if let background {
                        // Under "思考中" it runs beside the work, whatever the records said.
                        backgroundWorkStrip(DeckBackgroundWork(phase: .alongside, tasks: background.tasks),
                                            agentName: transcript.agent_name)
                    }
                }
                Color.clear.frame(height: 20)
            } else if let transcript = liveTranscript, let background, background.phase == .turnEnded {
                backgroundWorkStrip(background, agentName: transcript.agent_name)
                Color.clear.frame(height: 20)
            }
            Color.clear.frame(height: 23)
        }
    }

    /// The width the rows are laid out at: the column less the margins (26 pt each side, the
    /// right one including the room a legacy scroll bar takes, shown or not). A width that
    /// depended on the bar re-wrapped every row when it appeared.
    private static func rowWidth(columnWidth: CGFloat) -> CGFloat {
        max(1, columnWidth - scrollBarGutter - 26 - max(0, 26 - scrollBarGutter))
    }

    private func conversation(columnWidth: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            DeckConversationList(
                items: listItems(),
                rowWidth: Self.rowWidth(columnWidth: columnWidth),
                selection: messageSelection,
                imageContext: imageContext
            ) { list in
                configureScrollBridgeCallbacks()
                scrollBridge.attach(to: list)
            }
            // Each conversation gets a list of its own; a conversation just entered (or its rows
            // built afresh) is covered until it is placed, one pass, normally before its first frame.
            .overlay {
                DeckConversationCover(reveal: reveal, identity: scrollViewIdentity, color: palette.canvasBg)
            }
            .id(conversationIdentity)
            .background(palette.canvasBg)
            .onAppear {
                updateImageContext()
                configureScrollBridgeCallbacks()
                scheduleRevealFallback()
                let key = store.activeThreadKey
                scrollBridge.onThreadChanged(
                    newKey: key,
                    transcript: store.activeTranscript,
                    savedBookmark: key.flatMap { store.scrollBookmark(for: $0) }
                )
            }
            // `onAppear` sits outside the `.id` and runs once, not once per conversation.
            .onChange(of: conversationIdentity) { _, _ in
                updateImageContext()
                messageSelection.reset()
                scheduleRevealFallback()
            }
            .onReceive(NotificationCenter.default.publisher(for: Self.rebuildForTesting)) { _ in
                rebuildGeneration &+= 1
            }
            // Rebuilt rows start over: covered, then placed at the latest message.
            .onChange(of: rebuildGeneration) { _, _ in
                configureScrollBridgeCallbacks()
                scheduleRevealFallback()
                scrollBridge.rebuildRows()
                scrollBridge.onThreadChanged(
                    newKey: store.activeThreadKey,
                    transcript: store.activeTranscript,
                    savedBookmark: nil
                )
            }
            .onChange(of: store.activeThreadKey) { _, newKey in
                configureScrollBridgeCallbacks()
                scrollBridge.onThreadChanged(
                    newKey: newKey,
                    transcript: store.activeTranscript,
                    savedBookmark: newKey.flatMap { store.scrollBookmark(for: $0) }
                )
            }
            .onChange(of: store.activeTranscript != nil) { _, hasTranscript in
                guard hasTranscript else { return }
                // Shown while it was still being read (the fallback): covered again while the
                // conversation that came is placed, not placed before the reader's eyes.
                if reveal.revealed == scrollViewIdentity, reveal.revealedWhileLoading {
                    DeckScrollTrace.log("cover again: the transcript came after the fallback")
                    reveal.revealed = nil
                }
                if reveal.revealed != scrollViewIdentity { scheduleRevealFallback() }
                scrollBridge.onTranscriptUpdated(threadKey: store.activeThreadKey, transcript: store.activeTranscript)
            }
            .onChange(of: transcriptSignature) { _, _ in
                updateImageContext()
                scrollBridge.onTranscriptUpdated(threadKey: store.activeThreadKey, transcript: store.activeTranscript)
            }
            .onChange(of: store.scrollToBottomTrigger) { _, _ in
                scrollBridge.forceScrollToBottom()
            }
            .overlay(alignment: .bottomTrailing) {
                if !isNearBottom && store.hasActiveThread {
                    Button {
                        scrollBridge.forceScrollToBottom()
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fg)
                            .frame(width: 32, height: 32)
                            .background(palette.raisedBg, in: Circle())
                            .overlay(Circle().stroke(palette.borderStrong, lineWidth: 1))
                            .shadow(color: .black.opacity(palette.isDark ? 0.42 : 0.12), radius: 10, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 22)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .accessibilityLabel("滚动到底部")
                }
            }
        }
    }

    /// The conversations earlier agents held in this tab, each closed by a line naming the switch.
    private func carriedItems(_ segments: [DeckCarriedSegment]) -> [DeckConversationListView.Item] {
        var items: [DeckConversationListView.Item] = []
        let isDark = palette.isDark
        for (segmentIndex, segment) in segments.enumerated() {
            for (turnIndex, turn) in segment.displayTurns.enumerated() {
                let selectable = selectableRowID == turn.id
                let row = DeckConversationRow(id: turn.id, turnID: turn.id, content: .turn(turn), continuesTurn: false)
                items.append(DeckConversationListView.Item(
                    id: turn.id,
                    estimate: { row.estimatedHeight(width: $0) },
                    sameContent: { ($0.payload as? (DeckTranscriptTurn, Bool, Bool)).map { $0.0 == turn && $0.2 == isDark } ?? false },
                    sameView: { ($0.payload as? (DeckTranscriptTurn, Bool, Bool)).map { $0.0 == turn && $0.1 == selectable && $0.2 == isDark } ?? false },
                    payload: (turn, selectable, isDark)
                ) {
                    AnyView(
                        DeckTimelineTurnRow(
                            turn: turn,
                            agentName: segment.agentName,
                            isWorkingLastTurn: false,
                            palette: self.palette,
                            onQuote: { txt in
                                self.quote(
                                    txt,
                                    author: turn.kind == .user ? "你" : segment.agentName,
                                    conversationAgent: segment.agentName,
                                    fromEarlierAgent: true
                                )
                            },
                            onPointerEnter: { self.makeSelectable(turn.id) }
                        )
                        .equatable()
                        .environment(\.deckTextSelectable, selectable)
                        .environment(\.deckMessageSelectionScope, DeckMessageSelectionScope(
                            selection: self.messageSelection, order: segmentIndex * 10_000 + turnIndex,
                            messageID: "carried-\(segment.id)-\(turn.id)", path: "carried-\(segment.id)-\(turn.id)", row: turn.id
                        ))
                        .background(DeckTurnAnchor(turnID: turn.id).allowsHitTesting(false))
                    )
                })
            }
            let divider = "carried-divider-\(segment.id)"
            items.append(DeckConversationListView.Item(
                id: divider, estimate: { _ in 20 },
                sameContent: { ($0.payload as? Bool) == isDark }, sameView: { ($0.payload as? Bool) == isDark },
                payload: isDark
            ) {
                AnyView(
                    HStack(spacing: 10) {
                        Rectangle().fill(self.palette.border).frame(height: 1)
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(self.palette.fgTertiary)
                            Text("\(segment.agentName) → \(segment.nextAgentName)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(self.palette.fgSecondary)
                            Text(segment.switchedAt.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 11))
                                .foregroundStyle(self.palette.fgTertiary)
                        }
                        .fixedSize()
                        Rectangle().fill(self.palette.border).frame(height: 1)
                    }
                    .padding(.vertical, 2)
                    .deckHelp("已在此 Tab 从 \(segment.agentName) 切换到 \(segment.nextAgentName)，上方是切换前的对话记录")
                )
            })
        }
        return items
    }

    @ViewBuilder
    private var emptyAppServerThreadState: some View {
        VStack(spacing: 10) {
            DeckAgentIconView(
                preset: store.selectedAppServerThread?.provider.agentPreset ?? .codex,
                style: .tile,
                size: 40,
                palette: palette
            )
            Text("新的 \(store.activeThreadAgentName) 对话")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.fg)
            if !store.activeThreadCwd.isEmpty {
                Text(store.activeThreadCwd)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
            }
            Text("直接在下方输入任务目标，可在工具栏切换模型、推理强度、权限等级与 Plan 模式。")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.fgSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 84)
    }

    /// The agent at work, as t3code says it: a row of the work log, the brain where a tool's icon
    /// is and "思考中". Stopping is the composer's (its stop button, Esc).
    @ViewBuilder
    private func liveWorkingStrip(apiRetry: DeckLocalTrackAReader.APIRetry? = nil) -> some View {
        let since = store.activeThreadKey.flatMap { store.answeringSince(threadKey: $0) } ?? Date()
        let compacting = store.isActiveThreadCompacting
        HStack(alignment: .center, spacing: 7) {
            // A still glyph, not `ProgressView` or t3code's moving shine: an AppKit view in an
            // item of the conversation's lazy stack, or an animation SwiftUI redraws every frame
            // (idle cost per frame went from 0.6 to 4.2 ms). The elapsed time ticks every second.
            Image(systemName: apiRetry != nil ? "wifi.exclamationmark" : (compacting ? "arrow.down.right.and.arrow.up.left" : "brain"))
                .font(.system(size: 10.5))
                .foregroundStyle(apiRetry != nil ? palette.amber : palette.fgTertiary)
                .frame(width: 14)

            // A request Claude is retrying is not thinking: say what it waits on.
            Text(apiRetry?.label ?? (compacting ? "正在压缩上下文…" : "思考中"))
                .font(.system(size: 12))
                .foregroundStyle(apiRetry != nil ? palette.amber : palette.fgSecondary)

            TimelineView(.periodic(from: since, by: 1.0)) { ctx in
                let secs = max(0, Int(ctx.date.timeIntervalSince(since)))
                Text(secs < 60 ? "\(secs)s" : "\(secs / 60)m \(secs % 60)s")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
                    .monospacedDigit()
            }

            Spacer(minLength: 0)
        }
        // Lined up with the icons of the work log's rows.
        .padding(.leading, 14)
        .padding(.vertical, 5.5)
    }

    /// What the agent has running apart from its own turn (subagents, shells): waiting on them,
    /// beside its work, or after its turn. Subagents open read-only.
    private func backgroundWorkStrip(_ work: DeckBackgroundWork, agentName: String) -> some View {
        DeckBackgroundWorkStrip(
            work: store.nestedBackgroundWork(work),
            agentName: agentName,
            since: store.activeThreadKey.flatMap { store.workingSinceByThread[$0] },
            palette: palette,
            canOpen: { store.subagentLogPath(agentID: $0.id) != nil },
            onOpen: { store.openSubagent($0) }
        )
    }

    @ViewBuilder
    private func emptyAgentConversationState(agentName: String) -> some View {
        VStack(spacing: 10) {
            DeckAgentIconView(agentName: agentName, style: .tile, size: 40, palette: palette)
            Text("新的 \(agentName) 对话")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.fg)
            if !store.activeThreadCwd.isEmpty {
                Text(store.activeThreadCwd)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.fgTertiary)
            }
            Text("在下方输入任务，输入 @ 引用文件，或 / 使用命令。")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.fgSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 84)
    }

    private func emptyTerminalPreview(_ tail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)
                Text("当前会话尚未产生结构化对话，已实时接入终端缓冲")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
            }
            Text(tail.isEmpty ? "等待输出…" : tail)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(palette.terminalFg)
                .deckSelectableText()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(palette.codeBg, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.border, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func newTabAgentPickerView(_ tab: DeckPendingTab) -> some View {
        let host = store.hosts.first(where: { $0.id == tab.hostID })
        let isLocal = host?.config.isLocal ?? true
        let sessionName = store.sessionDisplayName(hostID: tab.hostID, sessionID: tab.sessionID)
        let isBusy = store.launchingPendingTabID == tab.id

        VStack(spacing: 18) {
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: isLocal ? "laptopcomputer" : "globe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isLocal ? palette.fgSecondary : palette.accent)
                    Text(host?.config.name ?? "Local Mac")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text("·")
                        .foregroundStyle(palette.fgTertiary)
                    Image(systemName: "folder")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgTertiary)
                    Text(sessionName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(palette.pillBg, in: Capsule())
                .overlay(Capsule().stroke(palette.border, lineWidth: 1))

                Text("选择一个 Coding Agent")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(palette.fg)

                Text("点击任意 Agent 立即在「\(sessionName)」新建标签页启动，或直接在下方输入框发送首条消息")
                    .font(.system(size: 12.8))
                    .foregroundStyle(palette.fgSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 500)
            }

            // Working Directory selector bar
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)

                if isEditingRemoteCwd && !isLocal {
                    TextField("工作目录路径（如 ~/workspace/project）", text: $remoteCwdDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fg)
                        .onSubmit {
                            store.updateDraftCwd(remoteCwdDraft)
                            isEditingRemoteCwd = false
                        }
                        .onExitCommand {
                            isEditingRemoteCwd = false
                        }

                    Button("确定") {
                        store.updateDraftCwd(remoteCwdDraft)
                        isEditingRemoteCwd = false
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .buttonStyle(.plain)
                } else {
                    Text(store.abbreviatedPath(tab.cwd, hostID: tab.hostID))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    Button(isLocal ? "更改目录…" : "编辑路径") {
                        if isLocal {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.allowsMultipleSelection = false
                            panel.prompt = "选择工作目录"
                            if !tab.cwd.isEmpty {
                                panel.directoryURL = URL(fileURLWithPath: (tab.cwd as NSString).expandingTildeInPath)
                            }
                            if panel.runModal() == .OK, let url = panel.url {
                                store.updateDraftCwd(url.path)
                            }
                        } else {
                            remoteCwdDraft = tab.cwd
                            isEditingRemoteCwd = true
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.accent)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 560)
            .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.border, lineWidth: 1))

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(store.listedAgents) { preset in
                    let available = store.isAgentAvailableForComposer(preset)
                    let isLaunchingThis = isBusy && store.launchingAgentInPendingTab == preset
                    DeckLaunchAgentCard(
                        preset: preset,
                        isSelected: store.effectiveComposerAgent == preset,
                        isAvailable: available,
                        isLaunching: isLaunchingThis,
                        palette: palette
                    ) {
                        guard available, !isBusy else { return }
                        Task {
                            await store.launchAgentInPendingTab(tabID: tab.id, agent: preset)
                        }
                    }
                    .disabled(!available || isBusy)
                }
            }
            .frame(maxWidth: 560)

            HStack(spacing: 16) {
                HStack(spacing: 5) {
                    DeckKeyCap("⌘T", palette: palette)
                    Text("新建 Tab")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgTertiary)
                }
                HStack(spacing: 5) {
                    DeckKeyCap("⇧⌘N", palette: palette)
                    Text("新建 Session")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgTertiary)
                }
                HStack(spacing: 5) {
                    DeckKeyCap("⇧⌘M", palette: palette)
                    Text("切换模型 / 推理强度")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgTertiary)
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }

    private var emptyNoSelectionState: some View {
        let recentThreads = Array(store.allUnifiedThreads.prefix(4))

        return VStack(spacing: 16) {
            VStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.cardBg)
                        .frame(width: 48, height: 48)
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.borderStrong, lineWidth: 1))
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(palette.fg)
                }

                Text("Fugue Agents")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(palette.fg)

                Text("选择下方的 Agent 与模型直接开始对话，或继续最近的上下文")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(store.listedAgents) { preset in
                    DeckLaunchAgentCard(
                        preset: preset,
                        isSelected: store.effectiveComposerAgent == preset,
                        palette: palette
                    ) {
                        onQuickLaunch(preset)
                    }
                }
            }
            .frame(maxWidth: 540)

            if !recentThreads.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("继续最近对话")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.fgTertiary)
                        .padding(.horizontal, 4)

                    ForEach(recentThreads) { item in
                        Button {
                            store.selectUnifiedThread(item)
                        } label: {
                            HStack(spacing: 10) {
                                DeckAgentIconView(agentName: item.agentName, style: .glyph, size: 16, palette: palette)
                                    .frame(width: 18)
                                Text(item.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(palette.fg)
                                    .lineLimit(1)
                                Spacer()
                                Text(item.subtitle)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgTertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: 540)
            }

            HStack(spacing: 18) {
                Button {
                    onOpenCommandPalette()
                } label: {
                    HStack(spacing: 5) {
                        DeckKeyCap("⌘K", palette: palette)
                        Text("命令面板")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    onQuickLaunch(.codex)
                } label: {
                    HStack(spacing: 5) {
                        DeckKeyCap("⌘N", palette: palette)
                        Text("新建线程")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    onAddRemoteHost()
                } label: {
                    HStack(spacing: 5) {
                        DeckKeyCap("⌘⇧K", palette: palette)
                        Text("接入远端主机")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }
}

/// Which conversation is shown; the others are covered until placed.
@Observable
final class DeckConversationReveal {
    var revealed: String?
    /// Shown by the fallback while its transcript was still being read (the loading line).
    @ObservationIgnored var revealedWhileLoading = false
}

private struct DeckConversationCover: View {
    let reveal: DeckConversationReveal
    let identity: String
    let color: Color

    var body: some View {
        if reveal.revealed != identity {
            color
        }
    }
}

/// A log of the conversation's scroll decisions, for chasing a jump seen in the real app.
/// Off unless `defaults write dev.fugue.deck DeckScrollTrace -bool true`; written to
/// ~/Library/Logs/FugueDeck/scroll-trace.log.
enum DeckScrollTrace {
    /// A test names its own file in `FUGUE_DECK_SCROLL_TRACE`.
    private static let testPath = ProcessInfo.processInfo.environment["FUGUE_DECK_SCROLL_TRACE"]
    static let enabled = testPath != nil || UserDefaults.standard.bool(forKey: "DeckScrollTrace")
    private static let start = Date()
    private static let handle: FileHandle? = {
        guard enabled else { return nil }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FugueDeck")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = testPath.map { URL(fileURLWithPath: $0) } ?? dir.appendingPathComponent("scroll-trace.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }()

    /// `scrollTo` the end requested since launch; tests count them.
    @MainActor static var followBottomRequests = 0

    /// Tests read the trace as it is written (the event, without the time).
    nonisolated(unsafe) static var testObserver: ((String) -> Void)?
    /// Where SwiftUI last laid out the end of the conversation (the sentinel's bottom), in the
    /// document; for tests, which measure "at the end" against it.
    @MainActor static var conversationEnd: CGFloat = 0

    static func log(_ message: @autoclosure () -> String) {
        if let testObserver { testObserver(message()) }
        guard enabled, let handle else { return }
        let line = String(format: "%9.3f ", Date().timeIntervalSince(start)) + message() + "\n"
        handle.write(Data(line.utf8))
    }
}

/// A collapse whose folded part started above the viewport (see `keepRowInPlace`).
struct DeckPendingCollapse {
    let rowID: String
    /// How far the viewport top was below the row's top before the collapse.
    let offset: CGFloat
    let rowHeight: CGFloat
    /// The end of the hold it belongs to; a later hold (a width change) has its own anchor.
    let until: Date

    /// Where the viewport top goes, below the row's top, once the row is `newRowHeight` high:
    /// up by all the height that folded, so the button and what follows it stay on screen
    /// where they were. Nil until the row has shrunk.
    func readerOffset(newRowHeight: CGFloat) -> CGFloat? {
        let folded = rowHeight - newRowHeight
        guard folded > 0.5 else { return nil }
        return offset - folded
    }
}

/// Where the conversation's viewport goes: the latest message on entry (or the saved position),
/// following new output while the reader is at the end, and staying put while they read further
/// up. The list (`DeckConversationListView`) places rows at measured heights in one pass, so a
/// placement is applied once and holds; this keeps the reader's intent and the saved positions.
@MainActor
final class DeckConversationScrollBridge: ObservableObject {
    private static let nearBottomThreshold: CGFloat = 72
    private static let entryRefreshWindow: TimeInterval = 5
    /// How long a row the reader expanded or collapsed is held in place.
    static let rowHold: TimeInterval = 0.6

    private weak var list: DeckConversationListView?
    private var isLiveScrolling = false
    private var lastScrollWheelInput: Date = .distantPast
    private var lastOffsetFromTop: CGFloat = 0
    private var bookmarkRefreshWork: DispatchWorkItem?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// True while the user is driving the scroll view (gesture, scroller drag or mouse wheel).
    var userIsScrolling: Bool {
        isLiveScrolling || Date().timeIntervalSince(lastScrollWheelInput) < 0.25
    }

    private var activeThreadKey: String?
    private var activeSignature: DeckTranscriptContentSignature = .empty
    private var hasTranscriptContent = false
    private var entryBookmark: DeckThreadScrollBookmark?
    private var awaitingInitialScroll = false
    /// Until this deadline a transcript change counts as the refresh of a just-entered tab
    /// (content that arrived while away) and not as live output in a tab the user is reading.
    private var entryRefreshDeadline: Date = .distantPast
    private var currentIsNearBottom = true
    /// A row being expanded or collapsed is held in place until then: the viewport moving with
    /// it is not the reader coming back to the end.
    private var holdUntil: Date = .distantPast
    /// Reads the position once that hold is over (`keepRowInPlace`).
    private var holdSettleWork: DispatchWorkItem?
    /// The placement asked for and not yet applied (no list yet, or not laid out).
    private var pendingAction: (key: String, action: DeckTabScrollAction)?

    var currentStoreState: (() -> (threadKey: String?, hasTranscript: Bool, signature: DeckTranscriptContentSignature))?
    var onNearBottomChanged: ((Bool) -> Void)?
    /// The conversation just entered is in place and can be shown.
    var onInitialPlacement: (() -> Void)?
    var onRebuildNeeded: (() -> Void)?
    var onBookmarkUpdated: ((String, DeckThreadScrollBookmark) -> Void)?

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func attach(to newList: DeckConversationListView) {
        guard list !== newList else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        list?.onScrollWheel = nil
        isLiveScrolling = false
        list = newList
        newList.isUserScrolling = { [weak self] in self?.userIsScrolling ?? false }
        newList.onPlaced = { [weak self] placement in self?.placed(placement) }
        // Synchronous: the reader leaving the end must be known before the next layout pass,
        // which would otherwise keep the viewport at the end.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: newList.contentView, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleScrollBoundsChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification, object: newList, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                DeckScrollTrace.log("userScrollStart \(self.traceMetrics())")
                self.isLiveScrolling = true
                self.yieldToUserScroll()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification, object: newList, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isLiveScrolling = false
                self.handleScrollBoundsChanged()
                self.scheduleBookmarkRefresh()
                // Output that came while the reader scrolled at the end is followed now.
                if self.currentIsNearBottom { self.list?.follow() }
            }
        })
        // A mouse wheel without gesture phases posts no live-scroll notifications. The list
        // reports every wheel event, the ones it takes from a table or code block included.
        newList.onScrollWheel = { [weak self] event in self?.noteScrollWheel(event) }
        if let pending = pendingAction, pending.key == activeThreadKey {
            pendingAction = nil
            applyScrollAction(pending.action, forKey: pending.key)
        } else if currentIsNearBottom {
            newList.place(.bottom)
        }
    }

    func onThreadChanged(newKey: String?, transcript: DeckStructuredTranscript?, savedBookmark: DeckThreadScrollBookmark?) {
        DeckScrollTrace.log("threadChanged \(newKey ?? "nil") transcript \(transcript.map { "\($0.turns.count) turns" } ?? "nil") bookmark \(savedBookmark.map { $0.isPinnedToBottom ? "pinned" : "at \($0.anchorTurnID ?? "-")+\($0.anchorOffset)" } ?? "none") \(traceMetrics())")
        bookmarkRefreshWork?.cancel()
        bookmarkRefreshWork = nil
        holdSettleWork?.cancel()
        holdSettleWork = nil
        pendingAction = nil
        activeThreadKey = newKey
        entryBookmark = savedBookmark
        entryRefreshDeadline = Date().addingTimeInterval(Self.entryRefreshWindow)
        hasTranscriptContent = transcript != nil
        activeSignature = DeckTranscriptContentSignature(transcript: transcript)
        guard let newKey else {
            awaitingInitialScroll = false
            setNearBottom(true)
            return
        }
        awaitingInitialScroll = true
        guard transcript != nil else {
            // Still loading; placed when it comes (`onTranscriptUpdated`).
            setNearBottom(true)
            list?.place(.bottom)
            return
        }
        applyScrollAction(DeckStore.resolveTabSwitchScrollAction(bookmark: savedBookmark, currentSignature: activeSignature), forKey: newKey)
    }

    func onTranscriptUpdated(threadKey: String?, transcript: DeckStructuredTranscript?) {
        guard let threadKey, threadKey == activeThreadKey, let transcript else { return }
        let newSig = DeckTranscriptContentSignature(transcript: transcript)
        let previousSig = activeSignature
        DeckScrollTrace.log("transcriptUpdated \(threadKey) turns \(transcript.turns.count) changed \(newSig != previousSig) awaitingInitial \(awaitingInitialScroll) entryBookmark \(entryBookmark != nil) nearBottom \(currentIsNearBottom) userScrolling \(userIsScrolling) \(traceMetrics())")
        hasTranscriptContent = true
        activeSignature = newSig
        if awaitingInitialScroll {
            applyScrollAction(DeckStore.resolveTabSwitchScrollAction(bookmark: entryBookmark, currentSignature: newSig), forKey: threadKey)
            return
        }
        // Fresh messages came in right after switching to a tab saved further up: to the latest.
        if let entry = entryBookmark, Date() < entryRefreshDeadline, newSig != entry.contentSignature {
            entryBookmark = nil
            applyScrollAction(.scrollToBottom, forKey: threadKey)
            return
        }
        guard newSig != previousSig else { return }
        if currentIsNearBottom && !userIsScrolling {
            // Live output while the reader is at the end: the list keeps the end in view.
            DeckScrollTrace.followBottomRequests &+= 1
            DeckScrollTrace.log("followBottom \(traceMetrics())")
            list?.follow()
        } else if let metrics = list {
            // The reader is further up: their row stays where it is (the list keeps it), and
            // the position they have seen with the new content is the one to come back to.
            entryBookmark = nil
            onBookmarkUpdated?(threadKey, makeBookmark(isPinnedToBottom: false, list: metrics, signature: newSig))
        }
    }

    /// "加载更早的记录" was clicked. The earlier turns come in above the rows on screen, which
    /// the list keeps where they are.
    func prepareForEarlierTurns(firstTurnID: String?) {
        DeckScrollTrace.log("earlierTurns requested before \(firstTurnID ?? "-") \(traceMetrics())")
        entryBookmark = nil
    }

    /// Builds and measures the rows afresh (the list keeps its scroll view).
    func rebuildRows() {
        DeckScrollTrace.log("rebuild rows \(traceMetrics())")
        list?.rebuild()
    }

    /// The reveal's fallback is about to show the conversation: at its end if that is where it goes.
    func prepareForFallbackReveal() {
        guard awaitingInitialScroll, currentIsNearBottom else { return }
        list?.place(.bottom)
    }

    func forceScrollToBottom() {
        guard let key = activeThreadKey else { return }
        entryBookmark = nil
        awaitingInitialScroll = false
        applyScrollAction(.scrollToBottom, forKey: key)
    }

    /// A row is about to change height because the reader expanded or collapsed something in
    /// it: it stays where it is on screen and the view stops following the bottom (it slid the
    /// text just opened away). A collapse from below what it folds, when that starts above the
    /// screen, keeps the button and what follows it in place instead.
    func keepRowInPlace(_ rowID: String, collapsing: Bool, fold: DeckFoldPlace? = nil, opensAt: CGFloat? = nil) {
        guard let list else { return }
        if currentIsNearBottom { setNearBottom(false) }
        holdUntil = Date().addingTimeInterval(Self.rowHold)
        let kept = list.keepRowInPlace(rowID, collapsing: collapsing, foldTop: fold?.top, foldEnd: fold?.end, opensAt: opensAt)
        DeckScrollTrace.log("keepRow \(rowID) collapsing \(collapsing) fold \(fold.map { "\($0.top)..\($0.end)" } ?? "-") \(kept ? "" : "not built ")\(traceMetrics())")
        // The viewport's moves during the hold are not read. A collapse that leaves it at the
        // very end moves nothing afterwards, so the position is read once the hold is over:
        // otherwise the view never followed the end again and the button to it stayed.
        holdSettleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, Date() >= self.holdUntil, !self.userIsScrolling else { return }
            self.handleScrollBoundsChanged()
        }
        holdSettleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rowHold + 0.05, execute: work)
    }

    private func noteScrollWheel(_ event: NSEvent) {
        guard let list, event.window === list.window else { return }
        let point = list.convert(event.locationInWindow, from: nil)
        guard list.bounds.contains(point) else { return }
        lastScrollWheelInput = Date()
        yieldToUserScroll()
    }

    /// The user took over: stop steering the viewport.
    private func yieldToUserScroll() {
        pendingAction = nil
        if awaitingInitialScroll {
            awaitingInitialScroll = false
            onInitialPlacement?()
        }
        entryBookmark = nil
    }

    private func applyScrollAction(_ action: DeckTabScrollAction, forKey key: String) {
        bookmarkRefreshWork?.cancel()
        bookmarkRefreshWork = nil
        guard let list else {
            pendingAction = (key, action)
            if action == .scrollToBottom { setNearBottom(true) }
            return
        }
        let placement: DeckConversationListView.Placement
        switch action {
        case .scrollToBottom:
            setNearBottom(true)
            placement = .bottom
        case .restoreOffset(let y):
            currentIsNearBottom = false
            placement = .offset(y)
        case .restoreAnchor(let turnID, let offset, let fallbackOffsetY):
            currentIsNearBottom = false
            placement = list.hasRow(turnID) ? .row(id: turnID, offset: offset) : .offset(fallbackOffsetY)
        }
        list.place(placement)
        DeckScrollTrace.log("scrollAction \(action) attempt 0 after step \(traceMetrics())")
    }

    /// The list applied a placement.
    private func placed(_ placement: DeckConversationListView.Placement) {
        guard let list, let key = activeThreadKey else { return }
        // Placed before its transcript came (the loading line): shown once that is placed.
        if awaitingInitialScroll, hasTranscriptContent {
            awaitingInitialScroll = false
            DeckScrollTrace.log("settled after 0 checks \(traceMetrics())")
            onInitialPlacement?()
        }
        switch placement {
        case .bottom:
            setNearBottom(true)
            onBookmarkUpdated?(key, DeckThreadScrollBookmark(isPinnedToBottom: true, offsetY: list.offsetFromTop, contentSignature: activeSignature))
        case .row(let id, let offset):
            let near = list.scrollableHeight <= 1 || list.distanceFromBottom <= 2
            setNearBottom(near)
            if near { list.follow() }
            var bookmark = makeBookmark(isPinnedToBottom: near, list: list, signature: activeSignature)
            if !near {
                // The position the user chose, so repeated round trips cannot drift.
                bookmark.anchorTurnID = id
                bookmark.anchorOffset = offset
            }
            onBookmarkUpdated?(key, bookmark)
        case .offset(let y):
            let near = list.scrollableHeight <= 1 || list.distanceFromBottom <= 2
            setNearBottom(near)
            if near { list.follow() }
            var bookmark = makeBookmark(isPinnedToBottom: near, list: list, signature: activeSignature)
            if !near { bookmark.offsetY = y }
            onBookmarkUpdated?(key, bookmark)
        }
        lastOffsetFromTop = list.offsetFromTop
    }

    private func handleScrollBoundsChanged() {
        guard let list else { return }
        let offset = list.offsetFromTop
        let movedUp = offset < lastOffsetFromTop - 0.5
        lastOffsetFromTop = offset
        if Date() < holdUntil {
            if userIsScrolling { holdUntil = .distantPast } else { return }
        }
        let distance = list.distanceFromBottom
        let withinThreshold = list.scrollableHeight <= 1 || distance <= Self.nearBottomThreshold
        let atBottom = list.scrollableHeight <= 1 || distance <= 2
        // Whether the conversation follows the bottom. The user scrolling up leaves it at once,
        // even within the threshold: otherwise the next bit of output, arriving while they were
        // still a few lines from the end, pulled them back down. Scrolling down near the end
        // follows again; layout alone neither leaves nor rejoins it, except at the very end.
        // The list's own passes keep the end in view while following, and the reader's row in
        // place otherwise: never a reason to leave or rejoin.
        let nearBottom: Bool
        if list.isLayingOut {
            nearBottom = currentIsNearBottom || atBottom
        } else if userIsScrolling {
            nearBottom = movedUp ? atBottom : withinThreshold
        } else if currentIsNearBottom {
            nearBottom = withinThreshold
        } else {
            nearBottom = atBottom
        }
        if nearBottom != currentIsNearBottom {
            setNearBottom(nearBottom)
            if nearBottom {
                if !userIsScrolling { list.follow() }
            } else {
                list.stopFollowing()
            }
        }
        // The rows around a conversation that just opened came in: the reader is where it opened.
        // The place saved stays the one they chose, and what came while they were away still
        // brings the latest (`onTranscriptUpdated`).
        guard !list.isAddingMargin, let key = bookmarkableThreadKey() else { return }
        entryBookmark = nil
        onBookmarkUpdated?(key, makeBookmark(isPinnedToBottom: nearBottom, list: list, signature: activeSignature))
        scheduleBookmarkRefresh()
    }

    /// The active thread, when what is on screen is its settled content under the user's control.
    private func bookmarkableThreadKey() -> String? {
        guard !awaitingInitialScroll, hasTranscriptContent, let key = activeThreadKey else { return nil }
        // Guard against bounds changes while SwiftUI swaps outgoing tab content before
        // `onChange(of: activeThreadKey)` delivers the incoming thread key.
        if let state = currentStoreState?() {
            guard state.threadKey == key, state.hasTranscript, state.signature == activeSignature else { return nil }
        }
        return key
    }

    /// Reads the position again once the scroll has come to rest.
    private func scheduleBookmarkRefresh() {
        bookmarkRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let key = self.bookmarkableThreadKey(), let list = self.list else { return }
            let near = list.scrollableHeight <= 1 || list.distanceFromBottom <= Self.nearBottomThreshold
            self.onBookmarkUpdated?(key, self.makeBookmark(isPinnedToBottom: near && self.currentIsNearBottom, list: list, signature: self.activeSignature))
        }
        bookmarkRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func makeBookmark(isPinnedToBottom: Bool, list: DeckConversationListView, signature: DeckTranscriptContentSignature) -> DeckThreadScrollBookmark {
        let anchor = isPinnedToBottom ? nil : list.anchorAtViewportTop()
        return DeckThreadScrollBookmark(
            isPinnedToBottom: isPinnedToBottom,
            offsetY: list.offsetFromTop,
            anchorTurnID: anchor?.id,
            anchorOffset: anchor?.offset ?? 0,
            contentSignature: signature
        )
    }

    private func setNearBottom(_ near: Bool) {
        currentIsNearBottom = near
        onNearBottomChanged?(near)
    }

    func traceMetrics() -> String {
        guard DeckScrollTrace.enabled || DeckScrollTrace.testObserver != nil, let list else { return "" }
        return String(format: "[top %.0f fromBottom %.0f docH %.0f]", list.offsetFromTop, list.distanceFromBottom, list.contentHeight)
    }
}

/// "加载更早的记录" at the top of a conversation whose start the reader has not read. Quiet: the
/// secondary text colour in a hairline capsule, filled under the pointer. No `ProgressView` while it loads: an
/// AppKit view in an item of the lazy stack (see `liveWorkingStrip`).
struct DeckEarlierTurnsButton: View {
    let loading: Bool
    let palette: DeckPalette
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            Button(action: action) {
                HStack(spacing: 6) {
                    Image(systemName: loading ? "ellipsis" : "arrow.up")
                        .font(.system(size: 10, weight: .medium))
                    Text(loading ? "正在加载更早的记录…" : "加载更早的记录")
                        .font(.system(size: 12))
                }
                .foregroundStyle(loading ? palette.fgTertiary : (hovering ? palette.fg : palette.fgSecondary))
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Capsule().fill(hovering && !loading ? palette.hoverBg : Color.clear))
                .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .onHover { hovering = $0 }
            .accessibilityLabel("加载更早的记录")
            Spacer(minLength: 0)
        }
        .frame(height: 26)
    }
}

/// Invisible AppKit view behind a turn row: the row's identity in the view hierarchy (tests find
/// the rows on screen by it).
final class DeckTurnAnchorNSView: NSView {
    var turnID: String = ""
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct DeckTurnAnchor: NSViewRepresentable {
    let turnID: String

    func makeNSView(context: Context) -> DeckTurnAnchorNSView {
        let view = DeckTurnAnchorNSView()
        view.turnID = turnID
        return view
    }

    func updateNSView(_ nsView: DeckTurnAnchorNSView, context: Context) {
        nsView.turnID = turnID
    }
}

/// The picture of the conversation held while it jumps to its end; it takes no clicks or scrolls.
final class DeckJumpCoverView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct DeckLaunchAgentCard: View {
    let preset: DeckAgentPreset
    let isSelected: Bool
    var isAvailable: Bool = true
    var isLaunching: Bool = false
    let palette: DeckPalette
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                DeckAgentIconView(preset: preset, style: .tile, size: 36, palette: palette)
                    .opacity(isAvailable ? 1.0 : 0.45)

                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.rawValue)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                    Text(isAvailable ? preset.subtitle : "当前环境未检测到命令")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)

                if isLaunching {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: hovered && isAvailable ? "arrow.up.right" : (isSelected ? "checkmark.circle.fill" : "arrow.up.right"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(
                            !isAvailable
                                ? palette.fgTertiary.opacity(0.25)
                                : (isSelected ? palette.accent : (hovered ? palette.fgSecondary : palette.fgTertiary.opacity(0.45)))
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                isSelected ? palette.selectedBg : (hovered && isAvailable ? palette.raisedBg : palette.cardBg),
                in: RoundedRectangle(cornerRadius: 11)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11).stroke(
                    isSelected ? palette.accent.opacity(0.55) : (hovered && isAvailable ? palette.borderStrong : palette.border),
                    lineWidth: 1
                )
            )
            .opacity(isAvailable ? 1.0 : 0.6)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

// MARK: - Editorial Timeline Row

struct DeckTimelineTurnRow: View, Equatable {
    let turn: DeckTranscriptTurn
    let agentName: String
    let isWorkingLastTurn: Bool
    let palette: DeckPalette
    let onQuote: (String) -> Void
    /// The pointer came onto the row: the conversation makes its text selectable.
    var onPointerEnter: () -> Void = {}
    /// A prompt Deck sent that the agent has not written to its conversation yet.
    var isPending: Bool = false
    /// 编辑 for a prompt that has not gone to the agent yet (`DeckStore.promptEditOffers`).
    var editOffer: DeckPromptEditOffer? = nil
    var onEdit: () -> Void = {}
    /// 编辑 and 立即发送 for a prompt waiting behind the agent's step ("排队中",
    /// `DeckStore.queuedPromptButtons`): shown beside the note, not only on hover.
    var queuedButtons: DeckQueuedPromptButtons? = nil
    var onSendNow: () -> Void = {}
    /// Render probes draw the row as the pointer leaves it: with its buttons showing.
    var startsHovered = false

    @State private var hovered = false
    @State private var copied = false

    /// What a button under the user's prompt does.
    enum PromptAction: Equatable {
        /// Copies the prompt as it was sent: quotes as the Markdown Deck sent ahead of it, image
        /// placeholders kept.
        case copy(String)
        /// Takes a prompt that has not gone to the agent yet back into the composer.
        case edit(DeckPromptEditOffer)
    }

    /// The buttons under a prompt: 复制, and 编辑 before it while the prompt has not gone to the
    /// agent (`edit`: Deck still holds it, or Claude Code queued it and gives it back on ↑).
    /// Deck does not edit a prompt the agent has (Claude Code's Rewind, Codex's thread revert).
    static func promptActions(for turn: DeckTranscriptTurn, edit: DeckPromptEditOffer? = nil) -> [PromptAction] {
        (edit.map { [.edit($0)] } ?? []) + [.copy(turn.text)]
    }

    /// What 编辑 says it does when the pointer rests on it.
    static func editHelp(_ offer: DeckPromptEditOffer, agentName: String) -> String {
        switch offer {
        case .withdraw:
            return "编辑：取回到输入框，这条消息不会发出"
        case .pullBack(let count) where count > 1:
            return "编辑：从 \(agentName) 的队列取回到输入框（同在终端里按 ↑）；排队中的 \(count) 条消息会一起取回"
        case .pullBack:
            return "编辑：从 \(agentName) 的队列取回到输入框（同在终端里按 ↑）"
        }
    }

    /// What 立即发送 says it does when the pointer rests on it, or why it is greyed out.
    static func sendNowHelp(_ offer: DeckSendNowOffer, agentName: String) -> String {
        switch offer {
        case .wholeQueue(let count) where count > 1:
            return "立即发送：\(agentName) 停下当前步骤，马上处理排队的消息；排队中的 \(count) 条消息会一起发出"
        case .wholeQueue:
            return "立即发送：\(agentName) 停下当前步骤，马上处理这条消息"
        case .cursorFirstFollowUp:
            return "立即发送：\(agentName) 马上处理队列最前的这条消息（同在终端里对空输入框按 Enter）"
        case .agentQueueAfterInterrupt:
            return "立即发送：\(agentName) 的这一轮被中断了，没有接着处理排队的消息；马上发出它（同在终端里对空输入框按 Enter）"
        case .unavailable(let why):
            return why
        }
    }

    /// The callbacks act on the store with the text they are handed, so a row is fully described
    /// by what it shows. Unchanged rows are skipped when the conversation is rebuilt, which
    /// happens for every streamed delta and every refresh.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isWorkingLastTurn == rhs.isWorkingLastTurn
            && lhs.isPending == rhs.isPending
            && lhs.editOffer == rhs.editOffer
            && lhs.queuedButtons == rhs.queuedButtons
            && lhs.agentName == rhs.agentName
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.turn == rhs.turn
    }

    var body: some View {
        Group {
            switch turn.kind {
            case .user:
                userMessageView
            case .command:
                commandStripView
                    .deckMessageSelectionBarrier("command")
            case .system:
                errorNoticeView
            case .notice:
                noticeDividerView
            case .assistant:
                assistantTurnView
            }
        }
        .onAppear { if startsHovered { hovered = true } }
    }

    /// A marker between messages: the turn was interrupted, the context was compacted.
    private var noticeDividerView: some View {
        HStack(spacing: 10) {
            Rectangle().fill(palette.border).frame(height: 1)
            Text(turn.text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgTertiary)
                .fixedSize()
            Rectangle().fill(palette.border).frame(height: 1)
        }
        .padding(.vertical, 2)
    }

    /// An error the agent reported instead of answering (a failed request, a model it could
    /// not load).
    private var errorNoticeView: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.red)
            DeckMessageText(text: Text(turn.text).font(.system(size: 12.5)), plain: turn.text, kind: .prose, key: "error")
                .foregroundStyle(palette.fg)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if hovered {
                copyButton(for: turn.text)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.red.opacity(0.32), lineWidth: 1))
        .onHover { inside in
            hovered = inside
            if inside { onPointerEnter() }
        }
    }

    private var userMessageView: some View {
        // The images the prompt carried are in the bubble under its text, in place of the
        // agents' "[Image #1]" placeholders.
        let shownText = DeckTurnImages.displayText(turn.text, imageCount: turn.images.count)
        return VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 72)
                Group {
                    // Quotes Deck sent ahead of the prompt are cards, as they were in the input.
                    if let sent = DeckSentPrompt.parse(shownText) {
                        DeckSentPromptColumn(spacing: 8) {
                            ForEach(Array(sent.quotes.enumerated()), id: \.offset) { index, quote in
                                DeckSentQuoteCard(quote: quote, palette: palette, selectionKey: "prompt-quote-\(index)")
                                    .layoutValue(key: DeckSentPromptColumn.Stretches.self, value: true)
                            }
                            promptBody(sent.text, showsEmpty: false)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            promptBody(shownText, showsEmpty: turn.images.isEmpty)
                        }
                    }
                }
                .padding(.horizontal, turn.images.isEmpty || !shownText.isEmpty ? 14 : 8)
                .padding(.vertical, turn.images.isEmpty || !shownText.isEmpty ? 10 : 8)
                .background(palette.userBubbleBg, in: RoundedRectangle(cornerRadius: 15))
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(palette.border, lineWidth: 1))
            }
            // Images the prompt attached or named, under the bubble.
            DeckInlineImageStrip(text: turn.text, palette: palette, alignment: .trailing)
                .padding(.leading, 72)

            // A prompt not yet in the agent's log looks like any other, unless it waits for the
            // agent to finish what it is doing (sent while it worked): then it says so, on the
            // line of the copy button, so the row keeps its height when the agent takes it up.
            // The note and the button share the spot under the bubble's right edge: the note
            // shows until the pointer is on the row, then the button takes its place. Side by
            // side, the invisible button pushed the note away from the edge. A failed send shows
            // as an error instead. A prompt that waits has 编辑 and 立即发送 beside its note at
            // all times (`queuedActionLine`).
            if let queuedButtons, DeckPendingPrompt.isQueuedTurnID(turn.id) {
                queuedActionLine(queuedButtons)
            } else {
                hoverActionLine
            }
        }
        // The whole row is the hover area. Without it only what is drawn counted: the buttons,
        // transparent until then, were outside it, so moving onto them ended the hover and they
        // disappeared before they could be clicked.
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle())
        .onHover { inside in
            hovered = inside
            if inside { onPointerEnter() }
        }
    }

    private var queuedNote: some View {
        queuedNote(interrupted: false)
    }

    /// "排队中", or, once the agent's turn was interrupted with the prompt still in its queue
    /// (Codex, TRAE: `DeckStore+QueueAfterInterrupt`), that it has not gone.
    private func queuedNote(interrupted: Bool) -> some View {
        Label(interrupted ? Self.interruptedQueuedNote(agentName: agentName) : "排队中，\(agentName) 完成当前步骤后处理",
              systemImage: interrupted ? "pause.circle" : "clock")
            .font(.system(size: 10.5))
            .foregroundStyle(palette.fgTertiary)
            .lineLimit(1)
    }

    static func interruptedQueuedNote(agentName: String) -> String {
        "\(agentName) 已中断，这条消息还没发出"
    }

    /// Under a prompt waiting behind the agent's step: the note, 编辑 and 立即发送 always (greyed
    /// out, with why, where the agent does not allow it), 复制 on hover.
    private func queuedActionLine(_ buttons: DeckQueuedPromptButtons) -> some View {
        HStack(spacing: 10) {
            // First, so what always shows keeps to the bubble's right edge.
            copyButton(for: turn.text, help: "复制这条消息")
                .opacity(hovered ? 1 : 0)
            queuedNote(interrupted: buttons.interrupted)
            queuedButton("编辑", systemImage: "pencil", enabled: editOffer != nil,
                         help: editOffer.map { Self.editHelp($0, agentName: agentName) } ?? buttons.editRefusal ?? "",
                         action: onEdit)
            queuedButton("立即发送", systemImage: "paperplane", enabled: buttons.sendNow.isAvailable,
                         help: Self.sendNowHelp(buttons.sendNow, agentName: agentName), action: onSendNow)
        }
        .fixedSize()
        .animation(.easeInOut(duration: 0.12), value: hovered)
    }

    /// A button of the queued line. Greyed out, it still says why when the pointer rests on it:
    /// the tooltip is on the button's frame, outside the disabled button.
    private func queuedButton(_ title: String, systemImage: String, enabled: Bool, help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            actionLabel(title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .contentShape(Rectangle())
        .deckHelp(help)
    }

    /// The buttons that show on hover under the prompt, in the place of the "排队中" note.
    private var hoverActionLine: some View {
        ZStack(alignment: .trailing) {
            if DeckPendingPrompt.isQueuedTurnID(turn.id) {
                queuedNote
                    .opacity(hovered ? 0 : 1)
            }
            HStack(spacing: 10) {
                ForEach(Array(Self.promptActions(for: turn, edit: editOffer).enumerated()), id: \.offset) { _, action in
                    switch action {
                    case .copy(let text):
                        copyButton(for: text, help: "复制这条消息")
                    case .edit(let offer):
                        Button(action: onEdit) {
                            actionLabel("编辑", systemImage: "pencil")
                        }
                        .buttonStyle(.plain)
                        .deckHelp(Self.editHelp(offer, agentName: agentName))
                    }
                }
            }
            .fixedSize()
            .opacity(hovered ? 1 : 0)
        }
        .animation(.easeInOut(duration: 0.12), value: hovered)
    }

    /// The prompt's own words and the images it carried.
    @ViewBuilder
    private func promptBody(_ text: String, showsEmpty: Bool) -> some View {
        if !text.isEmpty || showsEmpty {
            DeckMessageText(text: Text(text).font(.system(size: 13.8)), plain: text, kind: .prose, key: "prompt")
                .lineSpacing(4)
                .foregroundStyle(palette.fg)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !turn.images.isEmpty {
            DeckTurnImageGrid(images: turn.images, palette: palette,
                              numbered: turn.images.count > 1 && text.contains("[图"))
        }
    }

    private var commandStripView: some View {
        // A shell command reads "$ ls"; an agent's slash command carries its own "/".
        let isSlashCommand = turn.text.hasPrefix("/")
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if !isSlashCommand {
                    Text("$")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.fgTertiary)
                }
                Text(turn.text)
                    .font(.system(size: 12.2, weight: isSlashCommand ? .medium : .regular, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .deckSelectableText()
                    .lineLimit(2)
                Spacer()
                if hovered {
                    copyButton(for: turn.text)
                }
            }
            if let output = turn.output, !output.isEmpty {
                Text(output)
                    .font(.system(size: 11.8))
                    .foregroundStyle(palette.fgTertiary)
                    .lineSpacing(2)
                    .lineLimit(4)
                    .deckSelectableText()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.codeBg, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.border, lineWidth: 1))
        .onHover { inside in
            hovered = inside
            if inside { onPointerEnter() }
        }
    }

    private var assistantTurnView: some View {
        VStack(alignment: .leading, spacing: 10) {
            DeckChronologicalTurnStepsView(
                turn: turn,
                agentName: agentName,
                isWorkingLastTurn: isWorkingLastTurn && turn.text.isEmpty,
                palette: palette
            )

            if !turn.text.isEmpty {
                HStack(spacing: 12) {
                    Spacer()

                    Button {
                        onQuote(turn.text)
                    } label: {
                        actionLabel("引用", systemImage: "quote.opening")
                    }
                    .buttonStyle(.plain)
                    .deckHelp("引用到下一条消息（选中了文字时只引用选中的部分）")

                    copyButton(for: turn.text, help: "复制这条回复")
                }
                .fixedSize()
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

    /// An icon and its word, in the colour of the row's other buttons.
    private func actionLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5))
            Text(title)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(palette.fgSecondary)
        .fixedSize()
    }

    private func copyButton(for text: String, help: String = "复制") -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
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
        .deckHelp(help)
    }
}
