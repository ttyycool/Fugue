import AppKit
import SwiftUI

/// The top bar over the conversation, drawn as Fugue's pane header (`PaneHeaderView`): the
/// tab's program icon, its title (12 pt, the foreground) and its directory (11 pt, the secondary
/// ink, `~` for home), in a 36 pt row placed and centred as the terminal's header row is in its
/// sidebar layout (`deckHeaderRow`); the panel toggle and the thread's actions on the right, as
/// the header's 22 pt actions. Unlike the terminal's monochrome glyph, the icon is the agent's
/// coloured tile, as in Deck's sidebar.
///
/// It shows nothing else: the session, the agent's name and host are in the hover tooltip (the
/// sidebar shows them too), the working / waiting state is the sidebar row's dots and the
/// conversation's working strip, and the branch is in the strip under the composer.
public struct DeckThreadHeaderView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette

    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    @State private var isEditingPendingTitle = false
    @State private var pendingTitleDraft = ""
    @FocusState private var pendingTitleFocused: Bool

    public init(store: DeckStore, palette: DeckPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        let content = DeckThreadHeaderContent(store: store)
        ZStack {
            DeckWindowDragArea()

            HStack(spacing: 0) {
                leadingInfo(content)

                Spacer(minLength: 10)

                trailingActions
            }
            // Without the sidebar the row starts past the window's traffic lights and sidebar
            // toggle (`DeckRootView`), where the terminal's header then starts.
            .padding(.leading, store.sidebarVisible ? DeckThreadHeaderMetrics.leading : DeckThreadHeaderMetrics.leadingWithoutSidebar)
            .padding(.trailing, DeckThreadHeaderMetrics.actionTrailing)
            .deckHeaderRow()
        }
        .frame(height: DeckPalette.topChromeHeight)
        .background(palette.canvasBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1)
        }
    }

    /// Icon, title and path, as the terminal's pane header lays them out.
    @ViewBuilder
    private func leadingInfo(_ content: DeckThreadHeaderContent) -> some View {
        HStack(spacing: DeckThreadHeaderMetrics.spacing) {
            DeckThreadHeaderIcon(icon: content.icon, program: content.tileProgram, palette: palette)

            if case .thread = content.kind, isEditingTitle {
                renameField("对话标题", text: $titleDraft, focused: $titleFocused, onSubmit: commitRename) {
                    isEditingTitle = false
                }
            } else if case .pending(let id) = content.kind, isEditingPendingTitle {
                renameField("标签标题", text: $pendingTitleDraft, focused: $pendingTitleFocused, onSubmit: {
                    let next = pendingTitleDraft
                    isEditingPendingTitle = false
                    store.renamePendingTab(id: id, title: next)
                }) {
                    isEditingPendingTitle = false
                }
            } else {
                DeckThreadHeaderTitleLayout(spacing: DeckThreadHeaderMetrics.spacing) {
                    Text(content.title)
                        .font(.system(size: DeckThreadHeaderMetrics.titleSize))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .onTapGesture(count: 2) { beginRename(content) }
                    if !content.path.isEmpty {
                        Text(content.path)
                            .font(.system(size: DeckThreadHeaderMetrics.pathSize))
                            .foregroundStyle(palette.fg.opacity(DeckThreadHeaderMetrics.pathOpacity))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .deckHelp(content.help)
            }
        }
    }

    private func renameField(
        _ placeholder: String,
        text: Binding<String>,
        focused: FocusState<Bool>.Binding,
        onSubmit: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: DeckThreadHeaderMetrics.titleSize))
            .foregroundStyle(palette.fg)
            .frame(minWidth: 140, maxWidth: 280)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.accent, lineWidth: 1))
            // The text stays where the title was.
            .padding(.leading, -6)
            .focused(focused)
            .onSubmit(onSubmit)
            .onExitCommand(perform: onCancel)
            .onAppear { focused.wrappedValue = true }
    }

    private func beginRename(_ content: DeckThreadHeaderContent) {
        switch content.kind {
        case .thread:
            titleDraft = content.title
            isEditingTitle = true
        case .pending:
            pendingTitleDraft = content.title
            isEditingPendingTitle = true
        case .draft:
            break
        }
    }

    @ViewBuilder
    private var trailingActions: some View {
        HStack(spacing: DeckThreadHeaderMetrics.actionSpacing) {
            if let pendingTab = store.activePendingTab {
                DeckHeaderActionButton(symbol: "xmark", help: "关闭当前标签页 (⌘W)", palette: palette) {
                    store.closePendingTab(id: pendingTab.id)
                }
            }

            if let appThread = store.selectedAppServerThread {
                Menu {
                    if store.isLinkedToFugueTerminal {
                        Button("在 Terminal 中接管 (\(appThread.provider == .codex ? "codex" : "traex") resume)") {
                            Task { await store.resumeAppServerThreadInTerminal(provider: appThread.provider, threadID: appThread.threadID) }
                        }
                        Divider()
                    }
                    Button("分支新对话 (Fork)") {
                        Task { await store.forkAppServerThread(provider: appThread.provider, threadID: appThread.threadID) }
                    }
                    Button("压缩上下文 (Compact)") {
                        Task { await store.compactAppServerThread(provider: appThread.provider, threadID: appThread.threadID) }
                    }
                    Divider()
                    Button("复制 Thread ID") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(appThread.threadID, forType: .string)
                        store.showToast("已复制 Thread ID")
                    }
                } label: {
                    DeckHeaderActionGlyph(symbol: "ellipsis", hovering: false, palette: palette)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: DeckThreadHeaderMetrics.actionSide, height: DeckThreadHeaderMetrics.actionSide)
                .deckHelp("对话操作")
            }

            if store.hasActiveThread {
                // Opens and closes the Changes and Files panel; on while it is open, as the
                // terminal's toggled header action (Dock Pane). No line counts: the strip under
                // the composer shows them, next to the branch.
                DeckHeaderActionButton(symbol: "sidebar.right", help: "切换右侧变更与文件面板 (⌘D)",
                                       on: store.inspectorVisible, palette: palette) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        store.inspectorVisible.toggle()
                    }
                }
            }
        }
    }

    private func commitRename() {
        let next = titleDraft
        isEditingTitle = false
        if let appThread = store.selectedAppServerThread {
            Task {
                await store.renameAppServerThread(provider: appThread.provider, threadID: appThread.threadID, newName: next)
            }
        } else if let sess = store.selectedSession, let win = store.selectedWindow {
            Task {
                await store.renameWindow(hostID: store.selectedHostID, sessionID: sess.session_id, windowID: win.window_id, newLabel: next)
            }
        }
    }
}

/// One of the header's actions, drawn as the terminal's pane-header action (`PaneHeaderButton`):
/// an 11 pt glyph in a 22 pt square, the foreground at 35 % (50 % under the pointer, with a 4 %
/// circle wash); a toggled-on action in the accent at 77 % on a 6 % accent circle.
struct DeckHeaderActionButton: View {
    let symbol: String
    let help: String
    var on = false
    let palette: DeckPalette
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            DeckHeaderActionGlyph(symbol: symbol, hovering: hovering, on: on, palette: palette)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .deckHelp(help)
        .accessibilityLabel(help)
    }
}

struct DeckHeaderActionGlyph: View {
    let symbol: String
    let hovering: Bool
    var on = false
    let palette: DeckPalette

    var body: some View {
        let side = DeckThreadHeaderMetrics.actionSide
        Image(systemName: symbol)
            .font(.system(size: DeckThreadHeaderMetrics.actionSymbolSize, weight: .medium))
            .foregroundStyle(on ? palette.accent.opacity(0.77) : palette.fg.opacity(hovering ? 0.5 : 0.35))
            .frame(width: side, height: side)
            .background {
                Circle().fill(on ? palette.accent.opacity(0.06) : palette.fg.opacity(hovering ? 0.04 : 0))
            }
            .contentShape(Rectangle())
    }
}


/// Its content's own width, never more than `maxWidth`: longer content gets `maxWidth` and
/// truncates. (`.frame(maxWidth:)` instead fills up to `maxWidth` whatever the content.)
struct DeckCappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension View {
    func deckCappedWidth(_ maxWidth: CGFloat) -> some View {
        DeckCappedWidthLayout(maxWidth: maxWidth) { self }
    }
}
