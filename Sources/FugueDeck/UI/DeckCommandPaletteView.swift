import SwiftUI

    private struct PaletteEntry: Identifiable {
        enum Kind {
            case thread(DeckUnifiedThread)
            case action(run: () -> Void)
        }

        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let agentName: String?
        let shortcut: String
        let kind: Kind
    }

/// T3 Code & Codex Desktop `⌘K` Command Palette covering App-Server & Fugue Server threads + studio actions.
public struct DeckCommandPaletteView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onNewThread: (String, String?, DeckAgentPreset) -> Void
    let onAddRemoteHost: () -> Void

    @State private var query: String = ""
    @State private var highlightedIndex: Int = 0
    @FocusState private var searchFocused: Bool

    public init(
        store: DeckStore,
        palette: DeckPalette,
        onNewThread: @escaping (String, String?, DeckAgentPreset) -> Void,
        onAddRemoteHost: @escaping () -> Void
    ) {
        self.store = store
        self.palette = palette
        self.onNewThread = onNewThread
        self.onAddRemoteHost = onAddRemoteHost
    }

    public var body: some View {
        let entries = filteredEntries

        ZStack(alignment: .top) {
            Color.black.opacity(palette.isDark ? 0.52 : 0.24)
                .ignoresSafeArea()
                .onTapGesture {
                    store.commandPaletteOpen = false
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)

                    TextField("搜索对话、项目或运行命令…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.fg)
                        .focused($searchFocused)
                        .onSubmit {
                            executeHighlighted(in: entries)
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgTertiary)
                        }
                        .buttonStyle(.plain)
                    }

                    DeckKeyCap("Esc", palette: palette)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                if entries.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkle.magnifyingglass")
                            .font(.system(size: 20))
                            .foregroundStyle(palette.fgTertiary)
                        Text("没有匹配的对话或命令")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                    paletteRow(entry, isSelected: idx == highlightedIndex)
                                        .id(entry.id)
                                        .onTapGesture {
                                            executeEntry(entry)
                                        }
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 340)
                        .onChange(of: highlightedIndex) { _, newIdx in
                            if entries.indices.contains(newIdx) {
                                proxy.scrollTo(entries[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }

                HStack(spacing: 14) {
                    HStack(spacing: 4) {
                        DeckKeyCap("↑↓", palette: palette)
                        Text("选择")
                    }
                    HStack(spacing: 4) {
                        DeckKeyCap("↵", palette: palette)
                        Text("执行")
                    }
                    Spacer()
                    Text("\(entries.count) 项")
                        .monospacedDigit()
                }
                .font(.system(size: 11))
                .foregroundStyle(palette.fgTertiary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.cardBg)
                .overlay(alignment: .top) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }
            }
            .frame(width: 560)
            .background(palette.raisedBg, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.borderStrong, lineWidth: 1))
            .shadow(color: .black.opacity(palette.isDark ? 0.55 : 0.16), radius: 28, y: 12)
            .padding(.top, 88)
        }
        .onAppear {
            highlightedIndex = 0
            searchFocused = true
        }
        .onChange(of: query) { _, _ in
            highlightedIndex = 0
        }
        .onKeyPress(.escape) {
            store.commandPaletteOpen = false
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !entries.isEmpty {
                highlightedIndex = (highlightedIndex + 1) % entries.count
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !entries.isEmpty {
                highlightedIndex = (highlightedIndex - 1 + entries.count) % entries.count
            }
            return .handled
        }
    }

    @ViewBuilder
    private func paletteRow(_ entry: PaletteEntry, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            if let agentName = entry.agentName {
                DeckAgentIconView(agentName: agentName, style: .glyph, size: 15, palette: palette)
                    .frame(width: 20)
            } else {
                Image(systemName: entry.icon)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelected ? palette.fg : palette.fgSecondary)
                    .frame(width: 20)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fg)
                    .lineLimit(1)
                if !entry.subtitle.isEmpty {
                    Text(entry.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            if case .thread(let item) = entry.kind,
               let stat = store.diffStatByThread[item.id], !stat.isEmpty {
                DeckDiffStatPill(stat: stat, palette: palette)
            }

            if !entry.shortcut.isEmpty {
                DeckKeyCap(entry.shortcut, palette: palette)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? palette.selectedBg : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private var filteredEntries: [PaletteEntry] {
        var list: [PaletteEntry] = []

        for item in store.allUnifiedThreads {
            list.append(
                PaletteEntry(
                    id: "th:\(item.id)",
                    title: item.title,
                    subtitle: item.subtitle,
                    icon: item.backingIcon,
                    agentName: item.agentName,
                    shortcut: item.id == store.activeThreadKey ? "当前" : "",
                    kind: .thread(item)
                )
            )
        }

        let actions: [PaletteEntry] = [
            PaletteEntry(
                id: "act:new-tab",
                title: "新建 Tab（选择 Agent）",
                subtitle: "在当前 Session 下新建一个标签页并选择 Coding Agent",
                icon: "plus.square",
                agentName: nil,
                shortcut: "⌘T",
                kind: .action { _ = store.createNewTabInCurrentSession() }
            ),
            PaletteEntry(
                id: "act:new-session",
                title: "新建 Session",
                subtitle: "创建全新工作区 Session 并自动打开首个 Agent 选择标签",
                icon: "rectangle.stack.badge.plus",
                agentName: nil,
                shortcut: "⇧⌘N",
                kind: .action { _ = store.createNewSession(hostID: store.effectiveComposerHostID) }
            ),
            PaletteEntry(
                id: "act:new",
                title: "新建 Agent 对话",
                subtitle: "快速开始新的 Agent 标签页",
                icon: "square.and.pencil",
                agentName: nil,
                shortcut: "⌘N",
                kind: .action { _ = store.createNewTabInCurrentSession() }
            ),
            PaletteEntry(
                id: "act:remote",
                title: "连接远端 Fugue Server",
                subtitle: "通过 HTTP / WebSocket 或 Relay 配对链接接入远端主机",
                icon: "network",
                agentName: nil,
                shortcut: "⌘⇧K",
                kind: .action { onAddRemoteHost() }
            ),
            PaletteEntry(
                id: "act:diff",
                title: store.inspectorVisible ? "隐藏右侧 Diff 与文件面板" : "显示右侧 Diff 与文件面板",
                subtitle: "切换 Git Changes 与工作区文件树",
                icon: "sidebar.right",
                agentName: nil,
                shortcut: "⌘D",
                kind: .action { store.inspectorVisible.toggle() }
            ),
            PaletteEntry(
                id: "act:sidebar",
                title: store.sidebarVisible ? "收起左侧边栏" : "展开左侧边栏",
                subtitle: "专注单对话阅读与编辑视图",
                icon: "sidebar.left",
                agentName: nil,
                shortcut: "⌘B",
                kind: .action { store.sidebarVisible.toggle() }
            ),
            PaletteEntry(
                id: "act:theme",
                title: store.isDarkMode ? "切换为浅色外观 (Light)" : "切换为深色外观 (Dark)",
                subtitle: "同步调整窗口 Chrome、代码块高亮与 Diff 配色",
                icon: store.isDarkMode ? "sun.max" : "moon",
                agentName: nil,
                shortcut: "⌘⇧T",
                kind: .action { store.toggleTheme() }
            )
        ]
        list.append(contentsOf: actions)

        if store.activeThreadHasBottomTerminal {
            list.append(
                PaletteEntry(
                    id: "act:term",
                    title: store.bottomTerminalVisible ? "收起底部终端抽屉" : "打开底部终端抽屉",
                    subtitle: "查看与交互当前 Fugue Terminal 标签的输出",
                    icon: "terminal",
                    agentName: nil,
                    shortcut: "⌘J",
                    kind: .action {
                        if store.centerMode == .terminal {
                            store.centerMode = .conversation
                            store.bottomTerminalVisible = false
                        } else {
                            store.bottomTerminalVisible.toggle()
                            if store.bottomTerminalVisible {
                                Task { await store.refreshActiveBlockDetails() }
                            }
                        }
                    }
                )
            )
        }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        let terms = q.split(whereSeparator: \.isWhitespace).map(String.init)
        return list.filter { entry in
            let haystack = "\(entry.title) \(entry.subtitle) \(entry.shortcut)".lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    private func executeHighlighted(in entries: [PaletteEntry]) {
        guard entries.indices.contains(highlightedIndex) else { return }
        executeEntry(entries[highlightedIndex])
    }

    private func executeEntry(_ entry: PaletteEntry) {
        store.commandPaletteOpen = false
        switch entry.kind {
        case .thread(let item):
            store.selectUnifiedThread(item)
        case .action(let run):
            run()
        }
    }
}

private extension DeckUnifiedThread {
    var backingIcon: String {
        switch backing {
        case .appServer(let th): return th.provider.sfSymbol
        case .fugue: return "bubble.left.and.text.bubble.right"
        }
    }
}
