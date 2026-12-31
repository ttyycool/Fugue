import AppKit
import FugueStatusGlyphs
import FugueSettingsUI
import SwiftUI

/// Codex Desktop & T3 Code-aligned Studio Sidebar:
/// - Pinned threads
/// - Native `codex app-server` & `traex app-server` provider sections grouped cleanly by project folder
/// - Local Mac & Remote Fugue Server sessions
public struct DeckSidebarView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onNewThread: (String, String?, DeckAgentPreset) -> Void
    let onAddRemoteHost: () -> Void

    @State private var renamingThreadKey: String?
    @State private var renameDraft: String = ""
    @State private var renamingSessionKey: String?
    @State private var sessionRenameDraft: String = ""
    @State private var didAnchorInitialTerminalLoad: Bool = false
    /// A tab row being dragged (view-local: the store hears of it on release).
    @State private var tabDrag: DeckTabDragController
    /// A session group header being dragged (view-local: the store hears of it on release).
    @State private var sessionDrag: DeckSessionDragController

    public init(
        store: DeckStore,
        palette: DeckPalette,
        onNewThread: @escaping (String, String?, DeckAgentPreset) -> Void,
        onAddRemoteHost: @escaping () -> Void
    ) {
        self.init(store: store, palette: palette, onNewThread: onNewThread, onAddRemoteHost: onAddRemoteHost, tabDrag: nil, sessionDrag: nil)
    }

    /// `tabDrag` / `sessionDrag`: the drag controllers, for tests that move them themselves.
    init(
        store: DeckStore,
        palette: DeckPalette,
        onNewThread: @escaping (String, String?, DeckAgentPreset) -> Void,
        onAddRemoteHost: @escaping () -> Void,
        tabDrag: DeckTabDragController? = nil,
        sessionDrag: DeckSessionDragController? = nil
    ) {
        self.store = store
        self.palette = palette
        self.onNewThread = onNewThread
        self.onAddRemoteHost = onAddRemoteHost
        _tabDrag = State(initialValue: tabDrag ?? DeckTabDragController())
        _sessionDrag = State(initialValue: sessionDrag ?? DeckSessionDragController())
    }

    public var body: some View {
        let width = store.sidebarWidth
        // Laid out like the terminal's sidebar: the band above the list is title bar (the
        // traffic lights and the sidebar toggle are the window's, drawn by `DeckRootView`), the
        // top buttons sit at fixed offsets from the right edge, the footer at the bottom, and
        // nothing separates the sidebar from the rest of the window.
        ZStack(alignment: .topLeading) {
            DeckWindowDragArea()
                .frame(width: width, height: DeckWindowChromeGeometry.sectionTop)

            ScrollViewReader { scrollProxy in
                let localCount = store.hosts.first(where: \.config.isLocal)?.sessions.count ?? 0
                ScrollView {
                    // A plain stack, laid out like the terminal's sidebar: rows touch, groups
                    // sit 6 pt apart and hosts 10 pt. It has one item per host, so a lazy stack
                    // bought nothing, and the collapse animation needs rows that stay in place.
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear
                            .frame(height: 0)
                            .id("sidebar-top")

                        if store.sidebarShowsActivity {
                            // Fugue's Activity list: groups only, no pins, hosts or sessions.
                            activityList
                        } else {
                            sessionList
                        }
                    }
                    // The dragged tab's capsule, over the rows (the terminal's drag preview).
                    .overlay(alignment: .topLeading) { DeckTabDragCapsule(controller: tabDrag, palette: palette) }
                    .coordinateSpace(name: DeckTabDragController.space)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { frame in
                        // What of the list shows: a tab released above or below it goes back.
                        tabDrag.viewport.origin = CGPoint(x: 0, y: -frame.minY)
                    }
                    .padding(.bottom, 12)
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    tabDrag.viewport.size = size
                }
                // No scroll bar, as in the terminal: a legacy one takes 15 pt off every row.
                .scrollIndicators(.never)
                // Fugue's sidebar background menu, where no row or header has a menu of its own.
                .contextMenu {
                    DeckMenuContent(entries: backgroundMenu) { performBackgroundAction($0) }
                }
                .onAppear {
                    if localCount > 0 && !didAnchorInitialTerminalLoad {
                        didAnchorInitialTerminalLoad = true
                        scrollProxy.scrollTo("sidebar-top", anchor: .top)
                    }
                }
                // A new tab sits where Fugue adds its window, at the end of a long list maybe:
                // bring it into view (no further than that).
                .onChange(of: store.selectedPendingTabID) { _, tabID in
                    guard let tabID else { return }
                    DispatchQueue.main.async {
                        scrollProxy.scrollTo("row::pending-tab::\(tabID)")
                    }
                }
                .onChange(of: localCount) { _, newCount in
                    if newCount > 0 && !didAnchorInitialTerminalLoad {
                        didAnchorInitialTerminalLoad = true
                        DispatchQueue.main.async {
                            scrollProxy.scrollTo("sidebar-top", anchor: .top)
                        }
                    }
                }
            }
            .padding(.top, DeckWindowChromeGeometry.sectionTop)
            .padding(.bottom, 44)

            // The terminal's three top slots, right to left: New Tab, Command Palette, then
            // Activity.
            ForEach(Array(toolbarButtons.enumerated()), id: \.offset) { slot, button in
                button
                    .position(x: width - DeckWindowChromeGeometry.slotOffsets[slot], y: DeckWindowChromeGeometry.controlsCenter.y)
            }

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                DeckSidebarFooter(store: store, palette: palette, onAddRemoteHost: onAddRemoteHost)
            }
        }
        .frame(width: width)
        .background(palette.canvasBg)
        .onAppear { configureTabDrag() }
    }

    /// Where the tab and session drags get the list and send a release.
    private func configureTabDrag() {
        let store = store
        tabDrag.viewport = CGRect(x: 0, y: 0, width: store.sidebarWidth, height: 10_000)
        tabDrag.snapshot = { (Self.dragGroups(store: store), store.sidebarWidth) }
        tabDrag.openSession = { hostID, sessionID in
            if store.isSessionCollapsed(hostID: hostID, sessionID: sessionID) {
                store.toggleSessionCollapsed(hostID: hostID, sessionID: sessionID)
            }
        }
        tabDrag.perform = { outcome in await Self.performTabDrop(outcome, store: store) }
        sessionDrag.snapshot = { Self.sessionDragGroups(store: store) }
        sessionDrag.perform = { outcome in await Self.performSessionDrop(outcome, store: store) }
    }

    /// A released session group, through the server (`session.reorder`).
    static func performSessionDrop(_ outcome: DeckSessionDragOutcome, store: DeckStore) async {
        switch outcome {
        case .cancel:
            break
        case .reorder(let hostID, let sessionIDs):
            await store.reorderSessions(hostID: hostID, sessionIDs: sessionIDs)
        }
    }

    /// Visible real Fugue sessions per host, top to bottom, for dragging session headers.
    static func sessionDragGroups(store: DeckStore) -> [DeckSessionDragGroup] {
        var groups: [DeckSessionDragGroup] = []
        for host in store.hosts {
            for session in host.sessions {
                groups.append(DeckSessionDragGroup(hostID: host.id, sessionID: session.session_id))
            }
        }
        return groups
    }

    /// A released tab, through the server as the terminal moves it: `session.reorder_windows`
    /// along its session, `window.move` into another one or a new one.
    static func performTabDrop(_ outcome: DeckTabDragOutcome, store: DeckStore) async {
        switch outcome {
        case .cancel:
            break
        case .reorder(let hostID, let sessionID, let windowIDs):
            await store.reorderTabs(hostID: hostID, sessionID: sessionID, windowIDs: windowIDs)
        case .move(let hostID, let sessionID, let windowID, let toSessionID, let before, let after):
            await store.moveTab(hostID: hostID, sessionID: sessionID, windowID: windowID, to: .session(toSessionID),
                                before: before, after: after, dropped: true)
        case .newSession(let hostID, let sessionID, let windowID):
            await store.moveTab(hostID: hostID, sessionID: sessionID, windowID: windowID, to: .newSession)
        }
    }

    /// Tab rows can be dragged in the list by session, unfiltered (as in the terminal, whose
    /// filtered and Activity lists do not reorder).
    private var tabDragEnabled: Bool { !isSearching && !store.sidebarShowsActivity }

    /// The session groups as the list by session shows them, for a tab drag: each session's
    /// tabs as Fugue windows (a tab split into agent panes is one, with a row per pane; a thread
    /// linked to a tab is that tab), Deck's own threads and new tabs aside.
    static func dragGroups(store: DeckStore) -> [DeckTabDragGroup] {
        let linked = store.linkedTerminalByAppServerKey.mapValues(\.windowID)
        var groups: [DeckTabDragGroup] = []
        for host in store.hosts {
            for session in host.sessions {
                let linkedThreads = host.config.isLocal
                    ? store.linkedAppServerThreads(forSessionID: session.session_id, isDeckSession: session.isDeckManagedSession)
                    : []
                let order = store.fugueWindowOrder(hostID: host.id, sessionID: session.session_id)
                let rows = groupRows(windows: session.windows, linkedThreads: linkedThreads, linkedWindowIDs: linked,
                                     fugueWindowOrder: order, pendingTabs: [])
                var units: [DeckTabDragUnit] = []
                for row in rows {
                    let entry: (windowID: String, key: String)?
                    switch row {
                    case .window(let win):
                        entry = (win.fugueWindowID, DeckStore.threadKey(hostID: host.id, sessionID: session.session_id, windowID: win.window_id))
                    case .appThread(let thread):
                        entry = linked[thread.id].flatMap { order.contains($0) ? ($0, thread.id) : nil }
                    case .pendingTab:
                        entry = nil
                    }
                    guard let entry else { continue }
                    if let index = units.firstIndex(where: { $0.windowID == entry.windowID }) {
                        units[index].rowKeys.append(entry.key)
                    } else {
                        units.append(DeckTabDragUnit(windowID: entry.windowID, rowKeys: [entry.key]))
                    }
                }
                let all = host.allSessions.first(where: { $0.session_id == session.session_id })?.windows.count ?? units.count
                groups.append(DeckTabDragGroup(
                    hostID: host.id, sessionID: session.session_id, route: session.host_id ?? "",
                    collapsed: store.isSessionCollapsed(hostID: host.id, sessionID: session.session_id),
                    units: units, windowCount: all
                ))
            }
        }
        return groups
    }

    /// The list by host and session (the eye off): this Mac, then each remote host this Mac's
    /// server keeps, as Fugue's sidebar lists them.
    @ViewBuilder
    private var sessionList: some View {
        pinnedSectionIfNeeded

        ForEach(Array(store.hosts.enumerated()), id: \.element.id) { index, host in
            hostSection(host)
                .padding(.top, index > 0 ? DeckSidebarGeometry.hostSectionGap : 0)
        }
    }

    private var toolbarButtons: [AnyView] {
        [
            AnyView(DeckChromeButton(symbol: DeckSidebarSymbols.newTab, help: "新建 Tab (⌘T)", palette: palette) {
                _ = store.createNewTabInCurrentSession()
            }),
            AnyView(DeckChromeButton(symbol: DeckSidebarSymbols.commandPalette, help: "命令面板 (⌘K)", palette: palette) {
                store.commandPaletteOpen = true
            }),
            // Fugue's Show Activity: the list by what the agents report instead of by session.
            AnyView(DeckChromeButton(
                symbol: DeckSidebarSymbols.activity,
                help: DeckSidebarActivityCommand.tip(shown: store.sidebarShowsActivity),
                selected: store.sidebarShowsActivity,
                palette: palette
            ) {
                store.toggleSidebarActivity()
            }
            .overlay { DeckUnseenEyeDot(store: store, palette: palette) }),
        ]
    }

    // MARK: - Activity (Fugue's Show Activity)

    /// Fugue's Activity list (`WorkspaceView`, `priorityGroups`): Blocked, Failed, Working and Done,
    /// 6 pt apart, each a header that folds its rows (Blocked with a red dot after its name), the
    /// rows the agents' own rows, in the order the session list has them. With nothing to list:
    /// the current session's header and Fugue's line.
    @ViewBuilder
    private var activityList: some View {
        let sections = Self.activitySections(store: store)
        if sections.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let current = store.currentSidebarSession {
                    DeckFolderGroupHeader(
                        groupKey: "activity-empty::\(current.hostID)::\(current.sessionID)",
                        name: current.name,
                        isCollapsed: false,
                        isRenaming: false,
                        renameDraft: .constant(""),
                        palette: palette,
                        onToggleCollapse: { store.toggleSessionCollapsed(hostID: current.hostID, sessionID: current.sessionID) },
                        onNewTab: { _ = store.createNewTab(hostID: current.hostID, sessionID: current.sessionID) },
                        onCommitRename: {},
                        onCancelRename: {}
                    )
                    .equatable()
                }
                Text(DeckActivityEmptyState.message(searching: isSearching))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgTertiary)
                    .padding(.horizontal, DeckSidebarGeometry.groupTitleLeading)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    let collapsed = store.collapsedActivityGroups.contains(section.group)
                    VStack(alignment: .leading, spacing: 0) {
                        DeckFolderGroupHeader(
                            groupKey: "activity::\(section.group.rawValue)",
                            name: section.group.title,
                            badge: section.group.hasBadge ? DeckActivityGroupBadge.blocked : nil,
                            showsNewTab: false,
                            isCollapsed: collapsed,
                            isRenaming: false,
                            renameDraft: .constant(""),
                            palette: palette,
                            onToggleCollapse: { store.toggleActivityGroupCollapsed(section.group) },
                            onNewTab: {},
                            onCommitRename: {},
                            onCancelRename: {}
                        )
                        .equatable()
                        DeckSidebarCollapsibleRows(collapsed: collapsed) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(section.rows) { row in
                                    switch row.source {
                                    case .appThread(let thread):
                                        appServerThreadRow(thread, activityRow: row)
                                    case .window(let hostID, let session, let window):
                                        if let host = store.hosts.first(where: { $0.id == hostID }) {
                                            threadRow(host: host, session: session, win: window, activityRow: row)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, index > 0 ? DeckSidebarGeometry.groupGap : 0)
                }
            }
        }
    }

    // MARK: - Pinned

    @ViewBuilder
    private var pinnedSectionIfNeeded: some View {
        let pinnedKeys = store.pinnedThreadKeys
        let pinned = pinnedKeys.isEmpty ? [] : store.allUnifiedThreads.filter { pinnedKeys.contains($0.id) }
        if !pinned.isEmpty && store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    DeckSidebarSymbols.pinnedHeader.image
                        .foregroundStyle(palette.fgTertiary)
                    Text("已置顶")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fg.opacity(0.5))
                    Spacer()
                }
                .padding(.leading, DeckSidebarGeometry.groupTitleLeading)
                .frame(height: DeckSidebarGeometry.groupHeaderHeight)

                ForEach(pinned) { item in
                    Group {
                        switch item.backing {
                        case .appServer(let th):
                            appServerThreadRow(th)
                        case .fugue(let host, let sess, let win):
                            threadRow(host: host, session: sess, win: win)
                        }
                    }
                    .id("pinned::\(item.id)")
                }
            }
            .padding(.bottom, DeckSidebarGeometry.hostSectionGap)
        }
    }

    // MARK: - Deck Threads Inside Terminal Session

    @ViewBuilder
    private func appServerThreadRow(
        _ thread: DeckAppServerThreadSummary, activityRow: DeckActivityRow? = nil, dragGroupKey: String? = nil
    ) -> some View {
        let key = thread.id
        let isSelected = store.selectedAppServerThreadKey == key
        let isRenaming = renamingThreadKey == key
        let activity = store.threadActivityByKey[key] ?? (thread.isWorking ? .working : .idle)
        let isUnread = store.unreadCompletedThreads.contains(key)
        let isPinned = store.pinnedThreadKeys.contains(key)
        let agentName = thread.provider.displayName
        let dirSuffix = sidebarDirSuffix(title: thread.displayTitle, cwd: thread.cwd, agentName: agentName)

        Group {
            if let activityRow, !isRenaming {
                DeckSidebarActivityRowView(
                    rowKey: key, title: thread.displayTitle, agentName: agentName,
                    line: activityRow.line, age: activityRow.age(), group: activityRow.group, activity: activity,
                    isSelected: isSelected, isUnread: isUnread, palette: palette,
                    onSelect: { store.selectAppServerThread(provider: thread.provider, threadID: thread.threadID) },
                    onClose: { Task { await store.archiveAppServerThread(provider: thread.provider, threadID: thread.threadID) } }
                )
                .equatable()
            } else {
                DeckSidebarThreadRowView(
                    rowKey: key,
                    title: thread.displayTitle,
                    agentName: agentName,
                    dirSuffix: dirSuffix,
                    activity: activity,
                    waitingMessage: DeckSidebarThreadRowView.waitingCaption(activity: activity, message: nil),
                    isSelected: isSelected,
                    isUnread: isUnread,
                    isPinned: isPinned,
                    isRenaming: isRenaming,
                    renameDraft: $renameDraft,
                    palette: palette,
                    onSelect: {
                        store.selectAppServerThread(provider: thread.provider, threadID: thread.threadID)
                    },
                    onClose: {
                        Task { await store.archiveAppServerThread(provider: thread.provider, threadID: thread.threadID) }
                    },
                    onCommitRename: {
                        let target = renameDraft
                        renamingThreadKey = nil
                        Task {
                            await store.renameAppServerThread(provider: thread.provider, threadID: thread.threadID, newName: target)
                        }
                    },
                    onCancelRename: {
                        renamingThreadKey = nil
                    }
                )
                .equatable()
            }
        }
        .contextMenu {
            if store.isLinkedToFugueTerminal {
                Button("在 Terminal 中聚焦") {
                    Task {
                        if let link = store.linkedTerminalByAppServerKey[key] {
                            await store.focusInTerminal(blockID: link.blockID)
                        } else if let link = await store.ensureLinkedTerminalTabForAppServerThread(
                            provider: thread.provider,
                            threadID: thread.threadID,
                            cwd: thread.cwd,
                            title: thread.displayTitle
                        ) {
                            await store.focusInTerminal(blockID: link.blockID)
                        }
                    }
                }
                Button("在 Terminal 中接管 (\(thread.provider == .codex ? "codex" : "traex") resume)") {
                    Task { await store.resumeAppServerThreadInTerminal(provider: thread.provider, threadID: thread.threadID) }
                }
                Divider()
            }
            Button("重命名对话…") {
                renameDraft = thread.displayTitle
                renamingThreadKey = key
            }
            Button("从此处分支新对话 (Fork)") {
                Task { await store.forkAppServerThread(provider: thread.provider, threadID: thread.threadID) }
            }
            Button("压缩上下文 (Compact)") {
                Task { await store.compactAppServerThread(provider: thread.provider, threadID: thread.threadID) }
            }
            Button(isPinned ? "取消置顶" : "置顶对话") {
                store.togglePinThread(key)
            }
            if !thread.cwd.isEmpty {
                Divider()
                Button("复制工作目录") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(thread.cwd, forType: .string)
                    store.showToast("已复制工作目录")
                }
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: thread.cwd)
                }
            }
            Divider()
            Button("归档对话", role: .destructive) {
                Task { await store.archiveAppServerThread(provider: thread.provider, threadID: thread.threadID) }
            }
        }
        // A thread linked to a tab is that tab: it drags as the tab does.
        .modifier(DeckTabDragRowIfAny(
            controller: tabDrag, rowKey: key,
            windowID: dragGroupKey == nil || activityRow != nil ? nil : store.linkedTerminalByAppServerKey[key]?.windowID,
            groupKey: dragGroupKey ?? "",
            preview: DeckTabDragPreviewContent(title: thread.displayTitle, programName: "", agentName: agentName),
            palette: palette
        ))
        .id("row::\(key)")
    }

    // MARK: - Row Order

    /// A row of a session group.
    enum GroupRow: Identifiable {
        case appThread(DeckAppServerThreadSummary)
        case window(DeckWindowSnapshot)
        case pendingTab(DeckPendingTab)

        /// The row's key, as its row view and the selection name it.
        var id: String {
            switch self {
            case .appThread(let thread): return "thread::\(thread.id)"
            case .window(let window): return "window::\(window.window_id)"
            case .pendingTab(let tab): return "pending-tab::\(tab.id)"
            }
        }
    }

    /// A session group's rows, top to bottom: Deck's threads with no tab of their own in the
    /// session, then the session's tabs in Fugue's order (a tab linked to a thread shows as the
    /// thread's row, where the tab is), then the new tabs, where Fugue adds their windows. So a
    /// new tab's row gives way to its window's or thread's in place.
    static func groupRows(
        windows: [DeckWindowSnapshot],
        linkedThreads: [DeckAppServerThreadSummary],
        linkedWindowIDs: [String: String],
        fugueWindowOrder: [String],
        pendingTabs: [DeckPendingTab]
    ) -> [GroupRow] {
        let position = Dictionary(fugueWindowOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var unplaced: [GroupRow] = []
        var placed: [(position: Int, sequence: Int, row: GroupRow)] = []
        for thread in linkedThreads {
            if let windowID = linkedWindowIDs[thread.id], let at = position[windowID] {
                placed.append((at, placed.count, .appThread(thread)))
            } else {
                unplaced.append(.appThread(thread))
            }
        }
        for window in windows {
            placed.append((position[window.fugueWindowID] ?? fugueWindowOrder.count, placed.count, .window(window)))
        }
        placed.sort { ($0.position, $0.sequence) < ($1.position, $1.sequence) }
        return unplaced + placed.map(\.row) + pendingTabs.map(GroupRow.pendingTab)
    }

    /// The rows the sidebar lists for `hostID` with no search and no host sections, top to
    /// bottom, by the key the selection names them with, and whether each is highlighted.
    static func listedRows(store: DeckStore, hostID: String) -> [(key: String, selected: Bool)] {
        guard let host = store.hosts.first(where: { $0.id == hostID }) else { return [] }
        var rows: [(key: String, selected: Bool)] = []
        func add(_ row: GroupRow, sessionID: String) {
            switch row {
            case .appThread(let thread):
                rows.append((thread.id, store.selectedAppServerThreadKey == thread.id))
            case .window(let window):
                let selected = store.selectedAppServerThreadKey == nil && store.selectedPendingTabID == nil
                    && store.selectedHostID == host.id && store.selectedSessionID == sessionID
                    && store.selectedWindowID == window.window_id
                rows.append((DeckStore.threadKey(hostID: host.id, sessionID: sessionID, windowID: window.window_id), selected))
            case .pendingTab(let tab):
                rows.append(("pending-tab::\(tab.id)", store.selectedPendingTabID == tab.id))
            }
        }
        if host.config.isLocal {
            for thread in store.unassignedLinkedAppServerThreads { add(.appThread(thread), sessionID: "") }
        }
        for session in host.sessions {
            let threads = host.config.isLocal
                ? store.linkedAppServerThreads(forSessionID: session.session_id, isDeckSession: session.isDeckManagedSession)
                : []
            for row in groupRows(
                windows: session.windows, linkedThreads: threads,
                linkedWindowIDs: store.linkedTerminalByAppServerKey.mapValues(\.windowID),
                fugueWindowOrder: store.fugueWindowOrder(hostID: host.id, sessionID: session.session_id),
                pendingTabs: store.pendingTabs(forHostID: host.id, sessionID: session.session_id)
            ) {
                add(row, sessionID: session.session_id)
            }
        }
        for pending in store.pendingSessions(forHostID: host.id) {
            for tab in store.pendingTabs(forHostID: host.id, sessionID: pending.id) { add(.pendingTab(tab), sessionID: pending.id) }
        }
        return rows
    }

    // MARK: - Fugue's Host Sections

    private var isSearching: Bool {
        !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The host capsule on a session header: only outside host sections, where nothing else says
    /// which host runs it (Fugue's `remoteHostName: nil` inside a section).
    static func sessionHeaderHostName(_ session: DeckSessionSnapshot, inHostSection: Bool) -> String? {
        inHostSection ? nil : session.host_name
    }

    // MARK: - Fugue Terminal Hosts (1:1 Aligned)

    @ViewBuilder
    private func hostSection(_ host: DeckHostRuntime) -> some View {
        // With no remote server there is nothing to tell "此 Mac" apart from: no header, and its
        // rows always open (a collapse saved earlier would hide them with no way back).
        let showsHostHeader = !host.config.isLocal || store.hosts.contains { !$0.config.isLocal }
        let hostCollapsed = showsHostHeader && store.collapsedHostIDs.contains(host.id)
        let sessions = filteredSessions(host.sessions)
        let pendingSessionList = filteredPendingSessions(forHostID: host.id)
        let unassignedAppThreads: [DeckAppServerThreadSummary] = host.config.isLocal
            ? filteredLinkedAppServerThreads(store.unassignedLinkedAppServerThreads)
            : []

        VStack(alignment: .leading, spacing: 0) {
            if showsHostHeader {
                DeckHostHeaderRow(
                    host: host,
                    isCollapsed: hostCollapsed,
                    hasSessions: !sessions.isEmpty || !pendingSessionList.isEmpty || !unassignedAppThreads.isEmpty,
                    palette: palette,
                    onToggleCollapse: { store.toggleHostCollapsed(host.id) },
                    onCreateSession: {
                        _ = store.createNewSession(hostID: host.id)
                    },
                    onReconnect: { Task { await store.connectHost(id: host.id) } },
                    onEditHost: { store.editingRemoteHost = host.config },
                    onRemoveHost: { store.removeRemoteHost(id: host.id) },
                    canEdit: store.remoteHostsEditable,
                    onTogglePeerControl: {
                        store.setPeerControl(hostID: host.id, allowed: !host.config.allowPeerControl)
                    }
                )
            }

            DeckSidebarCollapsibleRows(collapsed: hostCollapsed) {
                if !host.isConnected && unassignedAppThreads.isEmpty && pendingSessionList.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(host.errorMessage ?? "尚未连接到服务端")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgTertiary)
                            .lineLimit(2)

                        Button {
                            Task { await store.connectHost(id: host.id) }
                        } label: {
                            Text(host.isConnecting ? "正在连接…" : "重新连接")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fg)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, DeckSidebarGeometry.groupTitleLeading)
                    .padding(.vertical, 6)
                } else if sessions.isEmpty && unassignedAppThreads.isEmpty && pendingSessionList.isEmpty {
                    // A host with no session shows nothing under its name, as Fugue Terminal's
                    // tab bar does (the "在 ⟨host⟩ 新建 Session…" row went, user report
                    // 2026-12-13): the header's New Session button and ⇧⌘N make one. A search
                    // that finds nothing still says so.
                    if !store.searchText.isEmpty {
                        Text("无匹配线程")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgTertiary)
                            .padding(.leading, DeckSidebarGeometry.rowLeading)
                            .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                            .frame(height: DeckSidebarGeometry.rowHeight, alignment: .leading)
                            .padding(.horizontal, DeckSidebarGeometry.rowInset)
                    }
                } else {
                    VStack(alignment: .leading, spacing: DeckSidebarGeometry.groupGap) {
                        if !unassignedAppThreads.isEmpty {
                            virtualDeckGroup(host: host, appThreads: unassignedAppThreads)
                        }
                        ForEach(sessions) { sess in
                            sessionGroup(host: host, session: sess)
                        }
                        // Where Fugue adds the session it makes for it: the new session's row
                        // stays in place when it gives way to Fugue's.
                        ForEach(pendingSessionList) { pendingSess in
                            pendingSessionGroup(host: host, session: pendingSess)
                        }
                    }
                    // A tab held under the host's last session would start a session here.
                    DeckNewSessionDropSlot(controller: tabDrag, hostID: host.id, palette: palette)
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DeckTabDragController.space)) } action: { [tabDrag] frame in
            tabDrag.frames.hosts[host.id] = frame
        }
        .onDisappear { [tabDrag] in tabDrag.frames.hosts[host.id] = nil }
    }

    @ViewBuilder
    private func virtualDeckGroup(host: DeckHostRuntime, appThreads: [DeckAppServerThreadSummary]) -> some View {
        let collapsed = store.isSessionCollapsed(hostID: host.id, sessionID: "__virtual_deck__")
        VStack(alignment: .leading, spacing: 0) {
            DeckFolderGroupHeader(
                groupKey: "\(host.id)::__virtual_deck__::\(appThreads.first?.cwd ?? "")",
                name: DeckStore.deckTerminalSessionLabel,
                isCollapsed: collapsed,
                isRenaming: false,
                renameDraft: .constant(""),
                palette: palette,
                onToggleCollapse: {
                    store.toggleSessionCollapsed(hostID: host.id, sessionID: "__virtual_deck__")
                },
                onNewTab: {
                    _ = store.createNewSession(hostID: host.id, label: DeckStore.deckTerminalSessionLabel, cwd: appThreads.first?.cwd)
                },
                onCommitRename: {},
                onCancelRename: {}
            )
            .equatable()
            DeckSidebarCollapsibleRows(collapsed: collapsed) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(appThreads) { th in
                        appServerThreadRow(th)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pendingSessionGroup(host: DeckHostRuntime, session: DeckPendingSession) -> some View {
        let collapsed = store.isSessionCollapsed(hostID: host.id, sessionID: session.id)
        let sessKey = "\(host.id)::\(session.id)"
        let childTabs = filteredPendingTabs(forHostID: host.id, sessionID: session.id, sessionName: session.label)

        VStack(alignment: .leading, spacing: 0) {
            DeckFolderGroupHeader(
                groupKey: "\(sessKey)::\(session.cwd)",
                name: session.label,
                isCollapsed: collapsed,
                isRenaming: renamingSessionKey == sessKey,
                renameDraft: $sessionRenameDraft,
                palette: palette,
                onToggleCollapse: {
                    store.toggleSessionCollapsed(hostID: host.id, sessionID: session.id)
                },
                onNewTab: {
                    _ = store.createNewTab(hostID: host.id, sessionID: session.id, cwd: session.cwd)
                },
                onBeginRename: {
                    sessionRenameDraft = session.label
                    renamingSessionKey = sessKey
                },
                onCommitRename: {
                    let target = sessionRenameDraft
                    renamingSessionKey = nil
                    Task { await store.renameSession(hostID: host.id, sessionID: session.id, newLabel: target) }
                },
                onCancelRename: {
                    renamingSessionKey = nil
                }
            )
            .equatable()
            .contextMenu {
                // A session Deck has not started in Fugue yet: nothing to move or host to act on.
                DeckMenuContent(entries: DeckSidebarMenus.sessionMenu(.init(state: DeckSessionMenuState()))) { action in
                    performSessionAction(
                        action, hostID: host.id, sessionID: session.id, name: session.label,
                        cwd: session.cwd
                    )
                }
            }

            DeckSidebarCollapsibleRows(collapsed: collapsed) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(childTabs) { tab in
                        pendingTabRow(tab)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sessionGroup(host: DeckHostRuntime, session: DeckSessionSnapshot, inHostSection: Bool = false) -> some View {
        let collapsed = store.isSessionCollapsed(hostID: host.id, sessionID: session.session_id)
        let sessKey = "\(host.id)::\(session.session_id)"
        let matchingWindows = filteredWindows(in: session)
        let childPendingTabs = filteredPendingTabs(forHostID: host.id, sessionID: session.session_id, sessionName: session.displayName)
        let linkedAppThreads: [DeckAppServerThreadSummary] = host.config.isLocal
            ? filteredLinkedAppServerThreads(
                store.linkedAppServerThreads(forSessionID: session.session_id, isDeckSession: session.isDeckManagedSession)
            )
            : []

        VStack(alignment: .leading, spacing: 0) {
            DeckFolderGroupHeader(
                groupKey: sessKey,
                name: session.displayName,
                remoteHostName: Self.sessionHeaderHostName(session, inHostSection: inHostSection),
                isCollapsed: collapsed,
                isRenaming: renamingSessionKey == sessKey,
                renameDraft: $sessionRenameDraft,
                palette: palette,
                sessionDrag: sessionDrag,
                sessionDragGroupKey: (tabDragEnabled && renamingSessionKey != sessKey) ? sessKey : nil,
                onToggleCollapse: {
                    store.toggleSessionCollapsed(hostID: host.id, sessionID: session.session_id)
                },
                onNewTab: {
                    _ = store.createNewTab(hostID: host.id, sessionID: session.session_id)
                },
                onBeginRename: {
                    sessionRenameDraft = session.displayName
                    renamingSessionKey = sessKey
                },
                onCommitRename: {
                    let target = sessionRenameDraft
                    renamingSessionKey = nil
                    Task { await store.renameSession(hostID: host.id, sessionID: session.session_id, newLabel: target) }
                },
                onCancelRename: {
                    renamingSessionKey = nil
                }
            )
            .equatable()
            .contextMenu {
                let state = store.sessionMenuState(hostID: host.id, sessionID: session.session_id)
                DeckMenuContent(entries: DeckSidebarMenus.sessionMenu(.init(state: state, isFiltering: isSearching))) { action in
                    performSessionAction(
                        action, hostID: host.id, sessionID: session.session_id, name: session.displayName,
                        cwd: nil
                    )
                }
            }

            DeckSidebarCollapsibleRows(collapsed: collapsed) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Self.groupRows(
                        windows: matchingWindows,
                        linkedThreads: linkedAppThreads,
                        linkedWindowIDs: store.linkedTerminalByAppServerKey.mapValues(\.windowID),
                        fugueWindowOrder: store.fugueWindowOrder(hostID: host.id, sessionID: session.session_id),
                        pendingTabs: childPendingTabs
                    )) { row in
                        switch row {
                        case .pendingTab(let tab): pendingTabRow(tab)
                        case .appThread(let th):
                            appServerThreadRow(th, dragGroupKey: tabDragEnabled ? sessKey : nil)
                        case .window(let win):
                            threadRow(host: host, session: session, win: win, dragGroupKey: tabDragEnabled ? sessKey : nil)
                        }
                    }
                }
            }
        }
        // Outlined while a dragged tab would go into it.
        .background { DeckTabDropOutline(controller: tabDrag, groupKey: sessKey, palette: palette) }
        .modifier(DeckSessionDragGroupModifier(controller: sessionDrag, groupKey: sessKey, palette: palette))
    }

    @ViewBuilder
    private func pendingTabRow(_ tab: DeckPendingTab) -> some View {
        let key = "pending-tab::\(tab.id)"
        let isSelected = store.selectedPendingTabID == tab.id
        let isRenaming = renamingThreadKey == key

        DeckSidebarPendingTabRowView(
            rowKey: key,
            title: store.shownTitle(of: tab),
            failedCommand: store.commandFailures[key].map { .init(name: $0.name, agent: tab.selectedAgent) },
            isSelected: isSelected,
            isLaunching: store.launchingPendingTabID == tab.id,
            isRenaming: isRenaming,
            renameDraft: $renameDraft,
            palette: palette,
            onSelect: {
                store.selectPendingTab(id: tab.id)
            },
            onClose: {
                store.closePendingTab(id: tab.id)
            },
            onCommitRename: {
                let target = renameDraft
                renamingThreadKey = nil
                store.renamePendingTab(id: tab.id, title: target)
            },
            onCancelRename: {
                renamingThreadKey = nil
            }
        )
        .equatable()
        .contextMenu {
            DeckMenuContent(entries: DeckSidebarMenus.pendingTabMenu()) { action in
                switch action {
                case .rename:
                    renameDraft = tab.title
                    renamingThreadKey = key
                case .close:
                    store.closePendingTab(id: tab.id)
                }
            }
        }
        .id("row::\(key)")
    }

    private func filteredPendingSessions(forHostID hostID: String) -> [DeckPendingSession] {
        let list = store.pendingSessions(forHostID: hostID)
        let q = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { sess in
            sess.label.lowercased().contains(q)
                || sess.cwd.lowercased().contains(q)
                || store.pendingTabs(forHostID: hostID, sessionID: sess.id).contains(where: { $0.title.lowercased().contains(q) })
        }
    }

    private func filteredPendingTabs(forHostID hostID: String, sessionID: String, sessionName: String) -> [DeckPendingTab] {
        let tabs = store.pendingTabs(forHostID: hostID, sessionID: sessionID)
        let q = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return tabs }
        if sessionName.lowercased().contains(q) {
            return tabs
        }
        return tabs.filter { $0.title.lowercased().contains(q) || $0.cwd.lowercased().contains(q) }
    }

    private func filteredLinkedAppServerThreads(_ threads: [DeckAppServerThreadSummary]) -> [DeckAppServerThreadSummary] {
        let q = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return threads }
        return threads.filter {
            $0.displayTitle.lowercased().contains(q)
                || $0.projectName.lowercased().contains(q)
                || $0.cwd.lowercased().contains(q)
        }
    }

    /// The tab's name; on the entries of a tab split into several agent panes, which pane it is.
    static func rowTitle(_ win: DeckWindowSnapshot, in session: DeckSessionSnapshot) -> String {
        guard win.isSplitPane else { return win.displayLabel }
        let panes = session.windows.filter { $0.fugueWindowID == win.fugueWindowID }
        guard let index = panes.firstIndex(where: { $0.window_id == win.window_id }) else { return win.displayLabel }
        return "\(win.displayLabel) · 分屏 \(index + 1)/\(panes.count)"
    }

    @ViewBuilder
    private func threadRow(
        host: DeckHostRuntime,
        session: DeckSessionSnapshot,
        win: DeckWindowSnapshot,
        activityRow: DeckActivityRow? = nil,
        dragGroupKey: String? = nil
    ) -> some View {
        let key = DeckStore.threadKey(hostID: host.id, sessionID: session.session_id, windowID: win.window_id)
        let isSelected = store.selectedAppServerThreadKey == nil
            && store.selectedHostID == host.id
            && store.selectedSessionID == session.session_id
            && store.selectedWindowID == win.window_id
        let isRenaming = renamingThreadKey == key
        let blk = win.activeAgentBlock ?? win.focusedBlock
        let activity = store.threadActivityByKey[key] ?? inferredBlockActivity(blk)
        let backgroundNote = store.backgroundWork(forThreadKey: key, block: blk)?.rowNote
        let todoProgress = store.todoProgressText(forThreadKey: key)
        let isUnread = store.unreadCompletedThreads.contains(key)
        let isPinned = store.pinnedThreadKeys.contains(key)
        // A window Deck just started an agent in shows as that agent while its shell starts it.
        let launchedAgent = blk?.detectedAgentName == nil ? store.launchedAgentWindows[win.fugueWindowID]?.agentName : nil
        let agentName = blk?.detectedAgentName ?? launchedAgent ?? blk?.program_name ?? "Shell"
        let commandName = blk?.runningCommandName
        let dirSuffix = Self.terminalTitlePath(
            window: win,
            block: blk,
            cwd: blk?.cwd ?? session.cwd,
            home: host.config.isLocal ? NSHomeDirectory() : nil
        )

        Group {
            if let activityRow, !isRenaming {
                DeckSidebarActivityRowView(
                    rowKey: key, title: Self.rowTitle(win, in: session), agentName: agentName, commandName: commandName,
                    line: activityRow.line, age: activityRow.age(), group: activityRow.group, activity: activity,
                    backgroundNote: backgroundNote, todoProgress: todoProgress, isSelected: isSelected, isUnread: isUnread, palette: palette,
                    onSelect: { store.selectThread(hostID: host.id, sessionID: session.session_id, windowID: win.window_id) },
                    onClose: { Task { await store.closeWindow(hostID: host.id, windowID: win.window_id) } }
                )
                .equatable()
            } else {
                DeckSidebarThreadRowView(
                    rowKey: key,
                    title: Self.rowTitle(win, in: session),
                    agentName: agentName,
                    programName: launchedAgent == nil ? (blk?.program_name ?? "") : "",
                    commandName: commandName,
                    dirSuffix: dirSuffix,
                    activity: activity,
                    backgroundNote: backgroundNote,
                    todoProgress: todoProgress,
                    waitingMessage: DeckSidebarThreadRowView.waitingCaption(
                        activity: activity, message: store.serverActivityByKey[key]?.blocked?.message),
                    isSelected: isSelected,
                    isUnread: isUnread,
                    isPinned: isPinned,
                    isRenaming: isRenaming,
                    renameDraft: $renameDraft,
                    palette: palette,
                    onSelect: {
                        store.selectThread(hostID: host.id, sessionID: session.session_id, windowID: win.window_id)
                    },
                    onClose: {
                        Task { await store.closeWindow(hostID: host.id, windowID: win.window_id) }
                    },
                    onCommitRename: {
                        let target = renameDraft
                        renamingThreadKey = nil
                        Task {
                            await store.renameWindow(
                                hostID: host.id,
                                sessionID: session.session_id,
                                windowID: win.window_id,
                                newLabel: target
                            )
                        }
                    },
                    onCancelRename: {
                        renamingThreadKey = nil
                    }
                )
                .equatable()
            }
        }
        .contextMenu {
            let cwd = (blk?.cwd).flatMap { $0.isEmpty ? nil : $0 } ?? (session.cwd.isEmpty ? nil : session.cwd)
            let context = DeckSidebarMenus.TabContext(
                state: store.tabMenuState(hostID: host.id, sessionID: session.session_id, windowID: win.window_id),
                // Fugue's Activity list is a filtered list: no moves up or down from it.
                isFiltering: isSearching || store.sidebarShowsActivity,
                canFocusInTerminal: blk.map { store.canFocusInTerminal(blockID: $0.block_id) } ?? false,
                isPinned: isPinned,
                directory: cwd,
                // A session Fugue runs on a remote host has its directories there.
                canRevealInFinder: host.config.isLocal && session.host_id == nil
            )
            DeckMenuContent(entries: DeckSidebarMenus.tabMenu(context)) { action in
                performTabAction(action, host: host, session: session, win: win, block: blk, directory: cwd)
            }
        }
        .modifier(DeckTabDragRowIfAny(
            controller: tabDrag, rowKey: key,
            windowID: dragGroupKey == nil || activityRow != nil || isRenaming ? nil : win.fugueWindowID,
            groupKey: dragGroupKey ?? "",
            preview: DeckTabDragPreviewContent(
                title: Self.rowTitle(win, in: session),
                programName: launchedAgent == nil ? (blk?.program_name ?? "") : "", agentName: agentName
            ),
            palette: palette
        ))
        .id("row::\(key)")
    }

    private func performTabAction(
        _ action: DeckSidebarMenus.TabAction,
        host: DeckHostRuntime,
        session: DeckSessionSnapshot,
        win: DeckWindowSnapshot,
        block: DeckBlockSnapshot?,
        directory: String?
    ) {
        let key = DeckStore.threadKey(hostID: host.id, sessionID: session.session_id, windowID: win.window_id)
        switch action {
        case .rename:
            renameDraft = win.displayLabel
            renamingThreadKey = key
        case .toggleMute:
            let muted = store.tabMenuState(hostID: host.id, sessionID: session.session_id, windowID: win.window_id).isMuted
            Task { await store.setTabMuted(hostID: host.id, sessionID: session.session_id, windowID: win.window_id, muted: !muted) }
        case .copyWebShellLink:
            Task { await store.copyWebShellLink(hostID: host.id, sessionID: session.session_id, windowID: win.window_id, blockID: block?.block_id) }
        case .moveUp, .moveDown:
            Task { await store.moveTab(hostID: host.id, sessionID: session.session_id, windowID: win.window_id, step: action == .moveUp ? -1 : 1) }
        case .moveToSession(let target):
            Task { await store.moveTab(hostID: host.id, sessionID: session.session_id, windowID: win.window_id, to: .session(target)) }
        case .moveToNewSession:
            Task { await store.moveTab(hostID: host.id, sessionID: session.session_id, windowID: win.window_id, to: .newSession) }
        case .focusInTerminal:
            if let blockID = block?.block_id {
                Task { await store.focusInTerminal(blockID: blockID) }
            }
        case .togglePin:
            store.togglePinThread(key)
        case .copyDirectory:
            guard let directory else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(directory, forType: .string)
            store.showToast("已复制工作目录")
        case .revealInFinder:
            if let directory {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
            }
        case .closePane:
            if let blockID = block?.block_id {
                Task { await store.closePane(hostID: host.id, blockID: blockID) }
            }
        case .closeTab:
            Task { await store.closeTab(hostID: host.id, windowID: win.window_id) }
        }
    }

    private func performSessionAction(
        _ action: DeckSidebarMenus.SessionAction,
        hostID: String,
        sessionID: String,
        name: String,
        cwd: String?
    ) {
        switch action {
        case .newTab:
            _ = store.createNewTab(hostID: hostID, sessionID: sessionID, cwd: cwd)
        case .rename:
            sessionRenameDraft = name
            renamingSessionKey = "\(hostID)::\(sessionID)"
        case .moveUp, .moveDown:
            Task { await store.moveSession(hostID: hostID, sessionID: sessionID, step: action == .moveUp ? -1 : 1) }
        case .close:
            Task { await store.closeSession(hostID: hostID, sessionID: sessionID) }
        }
    }

    // MARK: - Sidebar background menu

    private var backgroundMenu: [DeckMenuEntry<DeckSidebarMenus.BackgroundAction>] {
        let choices: [DeckSidebarMenus.HostChoice] = store.hosts.filter { !$0.config.isLocal }.map {
            .init(target: .deckHost($0.id), name: $0.config.name, isOnline: $0.isConnected)
        }
        return DeckSidebarMenus.backgroundMenu(currentSession: store.currentSidebarSession?.name, remoteHosts: choices)
    }

    private func performBackgroundAction(_ action: DeckSidebarMenus.BackgroundAction) {
        switch action {
        case .newTab:
            _ = store.createNewTabInCurrentSession()
        case .renameSession:
            guard let current = store.currentSidebarSession else { return }
            store.collapsedHostIDs.remove(current.hostID)
            sessionRenameDraft = current.name
            renamingSessionKey = "\(current.hostID)::\(current.sessionID)"
        case .closeSession:
            guard let current = store.currentSidebarSession else { return }
            Task { await store.closeSession(hostID: current.hostID, sessionID: current.sessionID) }
        case .newSession, .newSessionOn(.thisMac):
            _ = store.createNewSession(hostID: DeckHostConfig.localMac.id)
        case .newSessionOn(.deckHost(let id)):
            _ = store.createNewSession(hostID: id)
        case .addRemoteHost:
            onAddRemoteHost()
        }
    }

    private func filteredSessions(_ sessions: [DeckSessionSnapshot]) -> [DeckSessionSnapshot] {
        let q = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return sessions }
        return sessions.filter { sess in
            sess.displayName.lowercased().contains(q)
                || sess.cwd.lowercased().contains(q)
                || (sess.host_name?.lowercased().contains(q) ?? false)
                || sess.windows.contains(where: { $0.displayLabel.lowercased().contains(q) })
                || store.pendingTabs.contains(where: { $0.sessionID == sess.session_id && $0.title.lowercased().contains(q) })
        }
    }

    private func filteredWindows(in session: DeckSessionSnapshot) -> [DeckWindowSnapshot] {
        let q = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return session.windows }
        if session.displayName.lowercased().contains(q) || session.cwd.lowercased().contains(q)
            || (session.host_name?.lowercased().contains(q) ?? false) {
            return session.windows
        }
        return session.windows.filter { $0.displayLabel.lowercased().contains(q) }
    }

    private func inferredBlockActivity(_ block: DeckBlockSnapshot?) -> DeckActivityState {
        guard let block else { return .idle }
        return block.statusActivity ?? .idle
    }

    private func sidebarDirSuffix(title: String, cwd: String?, agentName: String) -> String? {
        let base = cwd.flatMap { path -> String? in
            let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return (clean as NSString).lastPathComponent
        } ?? ""
        guard !base.isEmpty else { return nil }
        let tLow = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aLow = agentName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard tLow == aLow || Self.genericTabTitles.contains(tLow), tLow != base.lowercased() else {
            return nil
        }
        return base
    }

    /// The terminal's `titlePath`: a tab's working directory (with `~`) after its title, unless
    /// the tab has a name of its own, or a program other than a coding agent reported the title
    /// (an editor, a pager; a shell that reports its directory as the title). Shown dimmed.
    static func terminalTitlePath(window: DeckWindowSnapshot, block: DeckBlockSnapshot?, cwd: String, home: String?) -> String? {
        guard window.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let label = block?.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        let clean = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let path = abbreviatedPath(clean, home: home)
        let title = (block?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if block?.detectedAgentName == nil, !title.isEmpty,
           !genericTabTitles.contains(title.lowercased()) {
            return nil
        }
        let shown = window.displayLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if shown == path || shown == clean || shown.hasSuffix(path) { return nil }
        return path
    }

    /// `~` for the home directory: this Mac's, or the usual home layouts on a remote host.
    static func abbreviatedPath(_ path: String, home: String?) -> String {
        if let home, !home.isEmpty, path == home || path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        if home == nil {
            for prefix in ["/home/", "/Users/"] where path.hasPrefix(prefix) {
                let rest = path.dropFirst(prefix.count)
                let user = rest.prefix { $0 != "/" }
                guard !user.isEmpty else { continue }
                return "~" + rest.dropFirst(user.count)
            }
            if path == "/root" || path.hasPrefix("/root/") { return "~" + path.dropFirst(5) }
        }
        return path
    }

    private static let genericTabTitles: Set<String> = [
        "claude", "claude code", "codex", "trae", "traex",
        "antigravity", "agy", "grok", "grok build", "grok-build",
        "cursor", "cursor-agent",
        "shell", "zsh", "bash", "sh", "terminal"
    ]
}

// MARK: - Shared sidebar pieces, measured against the terminal's sidebar

/// The SF Symbols the sidebar draws, each with its point size and weight. The views take them from
/// here; the Web Shell's Deck mode check (DeckWebChromeProbeTests, scripts/web-deck-ui.py) writes
/// them out and compares the page's own drawings of them.
enum DeckSidebarSymbols {
    struct Symbol: Equatable {
        let name: String
        let size: CGFloat
        let weight: Font.Weight

        init(_ name: String, _ size: CGFloat, _ weight: Font.Weight) {
            self.name = name
            self.size = size
            self.weight = weight
        }

        /// "name size weight", as the page marks its drawing of the symbol (`data-sf`).
        var id: String {
            let w: String
            switch weight {
            case .medium: w = "medium"
            case .semibold: w = "semibold"
            case .bold: w = "bold"
            default: w = "regular"
            }
            let s = size.rounded() == size ? String(Int(size)) : String(Double(size))
            return "\(name) \(s) \(w)"
        }
    }

    // The band over the list, and the window's sidebar toggle.
    static let newTab = Symbol("plus", 13, .medium)
    static let commandPalette = Symbol("command", 13, .medium)
    static let activity = Symbol("eye", 13, .medium)
    static let sidebarToggle = Symbol("sidebar.left", 13, .medium)
    // A host's header.
    static let thisMac = Symbol("laptopcomputer", 10.5, .semibold)
    static let remoteHost = Symbol("globe", 10.5, .semibold)
    static let hostFold = Symbol("chevron.right", 9, .bold)
    static let hostNewSession = Symbol("rectangle.stack.badge.plus", 11.5, .medium)
    /// The host menu's button: a borderless `Menu` draws its label's symbol itself, at 13 pt in the
    /// label colour, whatever font and colour the label asks for.
    static let hostMenu = Symbol("ellipsis", 13, .regular)
    // A session's header (and Activity's groups).
    static let sessionNewTab = Symbol("plus.circle", 13, .regular)
    static let sessionFold = Symbol("chevron.right", 11, .semibold)
    // Rows.
    static let pinnedHeader = Symbol("pin.fill", 9, .regular)
    static let rowPin = Symbol("pin.fill", 8.5, .regular)
    static let todo = Symbol("checklist", 8.5, .semibold)
    static let close = Symbol("xmark", 10, .medium)
    static let draft = Symbol("sparkles", 11, .semibold)
    // The footer.
    static let filter = Symbol("line.3.horizontal.decrease.circle", 15, .regular)
    static let filterOn = Symbol("line.3.horizontal.decrease.circle.fill", 15, .regular)
    static let clearFilter = Symbol("xmark.circle.fill", 12, .regular)
    static let newSession = Symbol("rectangle.stack.badge.plus", 13, .medium)
    static let addRemoteHost = Symbol(DeckSymbolImage.globeBadgePlus, 14, .regular)

    /// Every symbol by the role the page's check names it with.
    static let all: [String: Symbol] = [
        "newTab": newTab, "commandPalette": commandPalette, "activity": activity, "sidebarToggle": sidebarToggle,
        "thisMac": thisMac, "remoteHost": remoteHost, "hostFold": hostFold, "hostNewSession": hostNewSession,
        "hostMenu": hostMenu, "sessionNewTab": sessionNewTab, "sessionFold": sessionFold,
        "pinnedHeader": pinnedHeader, "rowPin": rowPin, "todo": todo, "close": close, "draft": draft,
        "filter": filter, "filterOn": filterOn, "clearFilter": clearFilter, "newSession": newSession,
        "addRemoteHost": addRemoteHost,
    ]
}

extension DeckSidebarSymbols.Symbol {
    /// The symbol at its size and weight.
    var image: some View { Image(systemName: name).font(.system(size: size, weight: weight)) }
}

/// The terminal sidebar's measurements (`TabSidebarGeometry`, `SidebarGroupHeader`,
/// `SidebarHostHeaderView` and `TabPill` in apps/macos/Sources/Terminal), so the Deck list lines up with it.
enum DeckSidebarGeometry {
    /// A tab row: 32 pt high, 9 pt in from each sidebar edge, rows touching.
    static let rowHeight: CGFloat = 32
    static let rowInset: CGFloat = 9
    static let rowLeading: CGFloat = 11
    static let rowTrailing: CGFloat = 10
    static let iconSide: CGFloat = 20
    static let captionSpacing: CGFloat = 7
    static let titleSize: CGFloat = 13
    /// Close (and the working dots in its place) is a 22 pt box, 5.75 pt in from the row's edge.
    static let closeSide: CGFloat = 22
    static let closeTrailingInset: CGFloat = 5.75
    /// A session header: 26 pt high, its name 22 pt in from the sidebar edge.
    static let groupHeaderHeight: CGFloat = 26
    static let groupTitleLeading: CGFloat = 22
    static let groupGap: CGFloat = 6
    static let hostHeaderHeight: CGFloat = 24
    static let hostSectionGap: CGFloat = 10

    /// The terminal's default ("snappy") workspace spring; nil when motion is reduced.
    @MainActor static var motion: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .interpolatingSpring(mass: 1, stiffness: 800, damping: 56.568542494923804)
    }
}

/// The terminal's `SidebarCollapsibleRows`: collapsing fades the rows out while they rise about
/// 6 pt, expanding fades them in as they slide down from about 14 pt above, and whatever is
/// below follows the rows' height. The rows stay in the hierarchy while they animate and leave
/// once the collapse has finished.
struct DeckSidebarCollapsibleRows<Content: View>: View {
    static var collapseRise: CGFloat { 6 }
    static var expandDrop: CGFloat { 14 }
    let collapsed: Bool
    @ViewBuilder let content: () -> Content
    @State private var present: Bool
    @State private var revealed: Bool
    /// The latest `collapsed`, for a completion that runs after the group was opened again.
    @State private var wantsCollapsed: Bool
    @State private var height: CGFloat = 0

    init(collapsed: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.collapsed = collapsed
        self.content = content
        _present = State(initialValue: !collapsed)
        _revealed = State(initialValue: !collapsed)
        _wantsCollapsed = State(initialValue: collapsed)
    }

    var body: some View {
        let motion = DeckSidebarGeometry.motion
        Group {
            if present {
                let settled = revealed && !collapsed
                VStack(alignment: .leading, spacing: 0) { content() }
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { geometry in
                            Color.clear
                                .onAppear { height = geometry.size.height }
                                .onChange(of: geometry.size.height) { _, value in height = value }
                        }
                    }
                    .opacity(revealed ? 1 : 0)
                    // The fade runs a little faster than the slide, as the terminal's does.
                    .animation(motion == nil ? nil : .easeOut(duration: 0.15), value: revealed)
                    .offset(y: revealed ? 0 : -(collapsed ? Self.collapseRise : Self.expandDrop))
                    .frame(height: settled ? nil : (revealed ? height : 0), alignment: .top)
                    .allowsHitTesting(!collapsed)
                    .accessibilityHidden(collapsed)
            }
        }
        .onChange(of: collapsed) { _, collapsed in
            wantsCollapsed = collapsed
            guard let motion else {
                present = !collapsed
                revealed = !collapsed
                return
            }
            if collapsed {
                withAnimation(motion, completionCriteria: .logicallyComplete) {
                    revealed = false
                } completion: {
                    if wantsCollapsed { present = false }
                }
            } else {
                present = true
                DispatchQueue.main.async {
                    guard !wantsCollapsed else { return }
                    withAnimation(motion) { revealed = true }
                }
            }
        }
    }
}

/// A row caption that fills the room the row leaves. An overlong caption is clipped at the end
/// with its last 6 pt faded, without an ellipsis (the terminal's `FadingTabCaption`).
private struct DeckFadingTabCaption: View {
    let text: Text

    var body: some View {
        text.lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { text.fixedSize(horizontal: true, vertical: true) }
            .clipped()
            .mask(alignment: .trailing) {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 6)
                }
            }
    }
}

/// the unseen-report dot, as Fugue's terminal draws it (`UnseenReportDot`): fitted to a 2x
/// capture in light mode, a 7 pt blue disc lit from the top inside a darker 0.75 pt edge, a 1 pt
/// white rim, a faint 1 pt ring around that and a shadow 1 pt below. The same mark sits on a tab's
/// tile and on the eye.
struct DeckUnseenReportDot: View {
    let dark: Bool
    /// A failed report: the red dot (`TabAttention.failedFill`). Blocked and done share the blue.
    var failed = false
    static let diameter: CGFloat = 7
    static let rim: CGFloat = 1
    static var outerDiameter: CGFloat { diameter + rim * 2 }
    static let fill = Color(.sRGB, red: 71 / 255, green: 108 / 255, blue: 191 / 255)
    static let edge = Color(.sRGB, red: 64 / 255, green: 97 / 255, blue: 171 / 255)
    /// Dark appearance (2x capture): an opaque (31,31,31) rim around a brighter disc,
    /// (118,185,255) at the top to (74,154,240) at the bottom, under a light edge that is strong
    /// at the top ((172,214,255)) and faint below.
    static let darkRim = Color(.sRGB, red: 31 / 255, green: 31 / 255, blue: 31 / 255)
    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255) }

    @ViewBuilder private var disc: some View {
        if dark {
            Circle().fill(LinearGradient(stops: failed ? TabAttention.failedDarkStops : [
                .init(color: Self.rgb(118, 185, 255), location: 0),
                .init(color: Self.rgb(79, 165, 254), location: 0.6),
                .init(color: Self.rgb(74, 154, 240), location: 1),
            ], startPoint: .top, endPoint: .bottom))
                .overlay(Circle().strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(0.42), location: 0),
                    .init(color: .white.opacity(0.08), location: 0.4),
                    .init(color: .white.opacity(0.07), location: 1),
                ], startPoint: .top, endPoint: .bottom), lineWidth: 1))
        } else {
            Circle().fill(failed ? TabAttention.failedFill : Self.fill)
                .overlay(Circle().fill(LinearGradient(stops: [
                    .init(color: .white.opacity(0.27), location: 0),
                    .init(color: .white.opacity(0), location: 0.6),
                    .init(color: .black.opacity(0.05), location: 1),
                ], startPoint: .top, endPoint: .bottom)))
                .overlay(Circle().strokeBorder(failed ? TabAttention.failedEdge : Self.edge, lineWidth: 0.75))
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.04))
                .frame(width: Self.outerDiameter + 2, height: Self.outerDiameter + 2)
            Circle().fill(dark ? Self.darkRim : .white)
                .frame(width: Self.outerDiameter, height: Self.outerDiameter)
                .shadow(color: .black.opacity(0.15), radius: 0.75, x: 0, y: 1)
            disc.frame(width: Self.diameter, height: Self.diameter)
        }
        .frame(width: Self.outerDiameter, height: Self.outerDiameter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The eye's dot: some open tab has a report nobody has seen (the Activity eye). Its own view,
/// so only it re-evaluates when the unseen set changes.
struct DeckUnseenEyeDot: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette

    var body: some View {
        // Fugue marks the eye only while the list is by session: Activity shows the reports.
        if store.hasUnseenReports && !store.sidebarShowsActivity {
            // Measured at 2x: centred 7.5 pt right of and 4.5 pt above the eye's centre.
            DeckUnseenReportDot(dark: palette.isDark).offset(x: 7.5, y: -4.5)
        }
    }
}

/// Three dots that light in turn while a tab is working, as in the terminal's sidebar: 3 pt
/// dots 2.5 pt apart, one wave every 0.9 s, every row in step.
///
/// The cycle is a Core Animation layer animation, which the window server runs by itself. A
/// SwiftUI `repeatForever` animation here made the whole window lay out and render on the main
/// thread for every frame, for as long as any tab was busy.
struct DeckWorkingDots: NSViewRepresentable {
    let color: Color
    var paused = false

    func makeNSView(context: Context) -> DeckWorkingDotsNSView { DeckWorkingDotsNSView() }

    func updateNSView(_ nsView: DeckWorkingDotsNSView, context: Context) {
        nsView.dotColor = NSColor(color)
        nsView.animating = !paused && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DeckWorkingDotsNSView, context: Context) -> CGSize? {
        DeckWorkingDotsNSView.contentSize
    }
}

final class DeckWorkingDotsNSView: NSView {
    static let contentSize = CGSize(width: 14, height: 10)
    static let period: CFTimeInterval = 0.9
    private static let dotSide: CGFloat = 3
    private static let gap: CGFloat = 2.5
    private static let samples = 36
    private static let cycleKey = "deck.working.cycle"

    private var dots: [CALayer] = []

    var dotColor: NSColor = .labelColor {
        didSet {
            guard dotColor != oldValue else { return }
            applyColor()
        }
    }

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            syncCycle()
        }
    }

    /// Dot `index`'s opacity at `phase` (0..<1) of the cycle; a paused row shows phase 0.
    static func opacity(index: Int, phase: Double) -> Double {
        0.3 + 0.7 * max(0, cos((phase - Double(index) / 3) * 2 * .pi))
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        for index in 0..<3 {
            let dot = CALayer()
            dot.cornerRadius = Self.dotSide / 2
            dot.opacity = Float(Self.opacity(index: index, phase: 0))
            layer?.addSublayer(dot)
            dots.append(dot)
        }
        applyColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize { Self.contentSize }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let originX = (bounds.width - 3 * Self.dotSide - 2 * Self.gap) / 2
        let originY = (bounds.height - Self.dotSide) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(
                x: originX + CGFloat(index) * (Self.dotSide + Self.gap),
                y: originY,
                width: Self.dotSide,
                height: Self.dotSide
            )
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Layer animations are dropped while the view is out of a window; add them again on return.
        if window != nil { syncCycle() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        var resolved = dotColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = dotColor.cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dots.forEach { $0.backgroundColor = resolved }
        CATransaction.commit()
    }

    private func syncCycle() {
        for (index, dot) in dots.enumerated() {
            if animating {
                if dot.animation(forKey: Self.cycleKey) == nil {
                    dot.add(Self.cycle(index: index), forKey: Self.cycleKey)
                }
            } else {
                dot.removeAnimation(forKey: Self.cycleKey)
            }
        }
    }

    /// One dot's repeating cycle, offset by the wall clock so every working row lights in step.
    static func cycle(index: Int, now: Date = Date()) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = (0...samples).map { opacity(index: index, phase: Double($0) / Double(samples)) }
        animation.keyTimes = (0...samples).map { NSNumber(value: Double($0) / Double(samples)) }
        animation.duration = period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.timeOffset = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        return animation
    }
}

/// Close, as the terminal draws it: a 10 pt medium xmark in a 22 pt box, with a faint circular
/// wash while the pointer is on it.
struct DeckTabCloseButton: View {
    let palette: DeckPalette
    let action: () -> Void

    @State private var hoverClose = false

    var body: some View {
        Button(action: action) {
            DeckSidebarSymbols.close.image
                .foregroundStyle(palette.fg.opacity(hoverClose ? 1 : 0.7))
                .frame(width: DeckSidebarGeometry.closeSide, height: DeckSidebarGeometry.closeSide)
                .background(Circle().fill(palette.fg.opacity(hoverClose ? 0.075 : 0)).frame(width: 20, height: 20))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoverClose = $0 }
        .deckHelp("关闭标签页")
        .accessibilityLabel("关闭标签页")
    }
}

/// A bare header glyph that brightens under the pointer (the terminal's plain chrome button).
private struct DeckSidebarGlyphButton: View {
    let symbol: DeckSidebarSymbols.Symbol
    var rotation: Double = 0
    let help: String
    let palette: DeckPalette
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            symbol.image
                .rotationEffect(.degrees(rotation))
                .foregroundStyle(palette.fg.opacity(hovered ? 1 : 0.5))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .deckHelp(help)
        .accessibilityLabel(help)
    }
}

/// A sidebar row's capsule: the selected row is filled, a hovered one gets a faint wash.
struct DeckSidebarRowSurface: ViewModifier {
    let selected: Bool
    let hovered: Bool
    let palette: DeckPalette

    func body(content: Content) -> some View {
        content
            .contentShape(Capsule())
            .background {
                if selected {
                    Capsule().fill(palette.selectedBg)
                } else if hovered {
                    Capsule().fill(palette.fg.opacity(0.04))
                }
            }
    }
}

/// The terminal's sidebar footer (`SidebarFooterView`): Filter on the left, which opens into
/// a 30 pt capsule with the filter field while the pointer is over it, the field has the cursor
/// or a filter is typed; New Session and Add Remote Host on the right. Centres 25 pt above the
/// bottom edge.
private struct DeckSidebarFooter: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onAddRemoteHost: () -> Void

    @State private var hoverPreview = false
    @State private var opened = false
    @State private var filterGlyphHovered = false
    @State private var showNewSessionHostPopover = false
    @FocusState private var fieldFocused: Bool

    private var filtering: Bool {
        !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var expanded: Bool { opened || filtering || hoverPreview || fieldFocused }

    private func openField() {
        opened = true
        fieldFocused = true
    }

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if expanded {
                    HStack(spacing: 4) {
                        Button(action: openField) {
                            (filtering ? DeckSidebarSymbols.filterOn : DeckSidebarSymbols.filter).image
                                .foregroundStyle(filtering ? palette.accent : (filterGlyphHovered ? palette.chromeInk : palette.chromeIcon))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { filterGlyphHovered = $0 }
                        .deckHelp("筛选")

                        TextField("筛选", text: $store.searchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fg)
                            .focused($fieldFocused)
                            .onExitCommand {
                                store.searchText = ""
                                opened = false
                                fieldFocused = false
                            }
                            .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18)

                        if filtering {
                            Button {
                                store.searchText = ""
                            } label: {
                                DeckSidebarSymbols.clearFilter.image
                                    .foregroundStyle(palette.fgTertiary)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            .deckHelp("清除筛选")
                            .padding(.trailing, 3)
                        } else {
                            Color.clear.frame(width: 5, height: 1).accessibilityHidden(true)
                        }
                    }
                    // Keeps the glyph where the collapsed button drew it.
                    .padding(.leading, 4)
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30)
                    .background(Capsule().fill(palette.fg.opacity(0.05)))
                    .overlay(Capsule().strokeBorder(palette.accent.opacity(filtering ? 0.45 : 0), lineWidth: 1))
                    // The capsule ends 8 pt before the New Session glyph.
                    .padding(.trailing, -4)
                } else {
                    DeckChromeButton(
                        symbol: DeckSidebarSymbols.filter, help: "筛选", hover: .plain, palette: palette,
                        action: openField
                    )
                }
            }
            .onHover { hoverPreview = $0 }

            if !expanded { Spacer(minLength: 0) }

            DeckChromeButton(
                symbol: DeckSidebarSymbols.newSession,
                help: store.hosts.count > 1 ? "新建 Session（选择主机）(⇧⌘N)" : "新建 Session (⇧⌘N)",
                hover: .plain, palette: palette
            ) {
                if store.hosts.count > 1 {
                    showNewSessionHostPopover.toggle()
                } else {
                    _ = store.createNewSession(hostID: DeckHostConfig.localMac.id)
                }
            }
            .popover(isPresented: $showNewSessionHostPopover, arrowEdge: .top) {
                DeckNewSessionHostPopover(
                    store: store,
                    palette: palette,
                    isPresented: $showNewSessionHostPopover,
                    onAddRemoteHost: onAddRemoteHost
                )
            }

            if !filtering {
                DeckChromeButton(
                    symbol: DeckSidebarSymbols.addRemoteHost, help: "连接远端 Fugue Server (⌘⇧K)", hover: .plain, palette: palette,
                    action: onAddRemoteHost
                )
            }
        }
        .frame(height: 30)
        .padding(.leading, DeckWindowChromeGeometry.footerHorizontalInset + 1)
        .padding(.trailing, DeckWindowChromeGeometry.footerHorizontalInset)
        .padding(.bottom, DeckWindowChromeGeometry.footerBottomInset)
        .animation(DeckSidebarGeometry.motion, value: expanded)
        .onChange(of: fieldFocused) { _, focused in
            if !focused && !filtering { opened = false }
        }
    }
}

private struct DeckHostHeaderRow: View {
    let host: DeckHostRuntime
    let isCollapsed: Bool
    let hasSessions: Bool
    let palette: DeckPalette
    let onToggleCollapse: () -> Void
    let onCreateSession: () -> Void
    let onReconnect: () -> Void
    var onEditHost: () -> Void = {}
    let onRemoveHost: () -> Void
    var canEdit = true
    var onTogglePeerControl: () -> Void = {}

    @State private var hovered = false

    /// Fugue's host header menu, with what Deck's own servers have; "允许此主机控制本 Mac 的终端" is
    /// checked when the host may reach this Mac's terminals (`fugue --host mac` there).
    private func menuEntries(includeNewSession: Bool) -> [DeckMenuEntry<DeckSidebarMenus.DeckHostAction>] {
        DeckSidebarMenus.deckHostMenu(
            name: host.config.name, isConnected: host.isConnected,
            allowsPeerControl: host.config.allowPeerControl, includeNewSession: includeNewSession, canEdit: canEdit
        )
    }

    private func perform(_ action: DeckSidebarMenus.DeckHostAction) {
        switch action {
        case .newSession: onCreateSession()
        case .editHost: onEditHost()
        case .reconnect: onReconnect()
        case .togglePeerControl: onTogglePeerControl()
        case .remove: onRemoveHost()
        }
    }

    /// Clicking the header only folds or unfolds the host, or reconnects a disconnected one. It never
    /// creates a session, even on an empty host: that takes the New Session button.
    private func activate() {
        if !host.isConnected {
            onReconnect()
        } else if hasSessions {
            onToggleCollapse()
        }
    }

    var body: some View {
        // New Session shows only on hover (an empty host no longer keeps it lit); the host menu also
        // stays visible while the host is disconnected, so Retry and friends remain reachable.
        let showActions = hovered || !host.isConnected

        HStack(spacing: 5) {
            Button(action: activate) {
                HStack(spacing: 5) {
                    (host.config.isLocal ? DeckSidebarSymbols.thisMac : DeckSidebarSymbols.remoteHost).image
                        .foregroundStyle(
                            host.isConnected
                                ? palette.fgSecondary
                                : (host.isConnecting ? palette.amber : palette.red.opacity(0.8))
                        )
                        .frame(width: 13)

                    Text(host.config.isLocal ? "此 Mac" : host.config.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fg.opacity(0.72))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    DeckSidebarSymbols.hostFold.image
                        .foregroundStyle(palette.fgTertiary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .opacity((hovered || isCollapsed) && hasSessions ? 1 : 0)
                        .animation(DeckSidebarGeometry.motion, value: isCollapsed)

                    Spacer(minLength: 4)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onCreateSession) {
                DeckSidebarSymbols.hostNewSession.image
                    .foregroundStyle(palette.fg.opacity(hovered ? 1 : 0.7))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .deckHelp("在 \(host.config.name) 新建 Session")
            .opacity((hovered && host.isConnected) ? 1 : 0)
            .allowsHitTesting(hovered && host.isConnected)

            if !host.config.isLocal {
                Menu {
                    DeckMenuContent(entries: menuEntries(includeNewSession: false), perform: perform)
                } label: {
                    DeckSidebarSymbols.hostMenu.image
                        .foregroundStyle(palette.fgTertiary)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 22, height: 22)
                .opacity(showActions ? 1 : 0)
                .allowsHitTesting(showActions)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: DeckSidebarGeometry.hostHeaderHeight)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            if host.config.isLocal {
                if host.isConnected {
                    Button {
                        onCreateSession()
                    } label: {
                        Label("新建会话于 此 Mac", systemImage: "rectangle.stack.badge.plus")
                    }
                }
            } else {
                DeckMenuContent(entries: menuEntries(includeNewSession: true), perform: perform)
            }
        }
    }
}

private struct DeckFolderGroupHeader: View, Equatable {
    /// Everything the callbacks capture besides the visible values (host, session, directory).
    let groupKey: String
    let name: String
    /// The remote host Fugue runs the session on, shown as the terminal shows it; nil on this Mac.
    var remoteHostName: String? = nil
    /// A small dot after the name (Fugue's Activity list marks its Blocked group with one).
    var badge: Color? = nil
    /// New Tab under the pointer; Fugue's Activity groups have none.
    var showsNewTab = true
    let isCollapsed: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let palette: DeckPalette
    var sessionDrag: DeckSessionDragController? = nil
    var sessionDragGroupKey: String? = nil
    let onToggleCollapse: () -> Void
    let onNewTab: () -> Void
    var onBeginRename: (() -> Void)? = nil
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    @State private var hovered = false
    @FocusState private var renameFocused: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // A header being renamed is always rebuilt, exactly as before.
        !lhs.isRenaming && !rhs.isRenaming
            && lhs.groupKey == rhs.groupKey
            && lhs.name == rhs.name
            && lhs.remoteHostName == rhs.remoteHostName
            && lhs.badge == rhs.badge
            && lhs.showsNewTab == rhs.showsNewTab
            && lhs.isCollapsed == rhs.isCollapsed
            && lhs.sessionDragGroupKey == rhs.sessionDragGroupKey
            && (lhs.onBeginRename == nil) == (rhs.onBeginRename == nil)
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        // The terminal's session header: an 11 pt medium name at half the foreground, and
        // New Tab and the chevron (a quarter turn when open) only under the pointer.
        HStack(spacing: 2) {
            if isRenaming {
                TextField("Session 名称", text: $renameDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fg)
                    .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 18)
                    .padding(.leading, 12)
                    .focused($renameFocused)
                    .onSubmit { onCommitRename() }
                    .onExitCommand { onCancelRename() }
                    .onAppear { renameFocused = true }
            } else {
                Button(action: onToggleCollapse) {
                    // A remote session as the terminal marks it: a network glyph before the name and
                    // the host's name in a capsule after it.
                    HStack(spacing: 4) {
                        if let host = remoteHostName, !host.isEmpty {
                            Image(systemName: "network")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.fg.opacity(0.42))
                                .accessibilityHidden(true)
                        }
                        Text(name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fg.opacity(0.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let host = remoteHostName, !host.isEmpty {
                            Text(host)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.fg.opacity(0.45))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(palette.fg.opacity(0.06), in: Capsule())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let badge {
                            Circle().fill(badge).frame(width: 4, height: 4).accessibilityHidden(true)
                        }
                    }
                    .padding(.leading, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        onBeginRename?()
                    }
                )
                .modifier(DeckSessionDragHandleModifier(
                    drag: sessionDrag.flatMap { controller in
                        sessionDragGroupKey.map { (controller: controller, groupKey: $0) }
                    }
                ))
            }

            HStack(spacing: 2) {
                if showsNewTab {
                    DeckSidebarGlyphButton(
                        symbol: DeckSidebarSymbols.sessionNewTab,
                        help: "在当前 Session 新建 Tab (⌘T)", palette: palette, action: onNewTab
                    )
                }
                DeckSidebarGlyphButton(
                    symbol: DeckSidebarSymbols.sessionFold,
                    rotation: isCollapsed ? 0 : 90,
                    help: isCollapsed ? "展开 Session" : "折叠 Session", palette: palette, action: onToggleCollapse
                )
                .animation(DeckSidebarGeometry.motion, value: isCollapsed)
            }
            .opacity(hovered && !isRenaming ? 1 : 0)
            .allowsHitTesting(hovered && !isRenaming)
            .accessibilityHidden(!hovered || isRenaming)
        }
        .padding(.trailing, 4)
        .frame(height: 25)
        .offset(y: -2)
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .padding(.bottom, 1)
        .frame(height: DeckSidebarGeometry.groupHeaderHeight)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

struct DeckSidebarPendingTabRowView: View, Equatable {
    /// Names the tab the callbacks act on. Two rows with the same key and the same visible
    /// values are interchangeable, so the row is skipped when its sidebar is rebuilt.
    let rowKey: String
    let title: String
    /// The registered command that did not start in it, and the agent it is for.
    var failedCommand: FailedCommand? = nil
    let isSelected: Bool
    let isLaunching: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let palette: DeckPalette
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    struct FailedCommand: Equatable {
        var name: String
        var agent: DeckAgentPreset
    }

    @State private var hovered = false
    @FocusState private var renameFocused: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // A row being renamed is always rebuilt, exactly as before.
        !lhs.isRenaming && !rhs.isRenaming
            && lhs.rowKey == rhs.rowKey
            && lhs.title == rhs.title
            && lhs.failedCommand == rhs.failedCommand
            && lhs.isSelected == rhs.isSelected
            && lhs.isLaunching == rhs.isLaunching
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        Group {
            if isRenaming {
                HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                    pendingTile
                    TextField("标签名称", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: DeckSidebarGeometry.titleSize))
                        .foregroundStyle(palette.fg)
                        .focused($renameFocused)
                        .onSubmit { onCommitRename() }
                        .onExitCommand { onCancelRename() }
                        .onAppear { renameFocused = true }
                }
                .padding(.leading, DeckSidebarGeometry.rowLeading)
                .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                .frame(height: DeckSidebarGeometry.rowHeight)
                .background(palette.raisedBg, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.accent, lineWidth: 1))
            } else {
                let caption = Text(title).font(.system(size: DeckSidebarGeometry.titleSize))
                    + Text(isLaunching ? " 启动中" : (failedCommand == nil ? " 选择 Agent" : ""))
                        .font(.system(size: DeckSidebarGeometry.titleSize))
                        .foregroundColor(isSelected ? palette.accent.opacity(0.85) : palette.fg.opacity(0.6))
                ZStack(alignment: .trailing) {
                    Button(action: onSelect) {
                        HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                            pendingTile
                            DeckFadingTabCaption(text: caption)
                                .foregroundStyle(palette.fg)
                                .opacity(isSelected ? 1 : 0.7)
                            // The room Close takes, kept in both hover states.
                            Color.clear.frame(width: 9.5, height: 9.5).accessibilityHidden(true)
                        }
                        .padding(.leading, DeckSidebarGeometry.rowLeading)
                        .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: DeckSidebarGeometry.rowHeight)
                        .clipped()
                        .modifier(DeckSidebarRowSurface(selected: isSelected, hovered: hovered, palette: palette))
                    }
                    .buttonStyle(.plain)

                    if let failedCommand, !isLaunching {
                        Circle()
                            .fill(palette.red)
                            .frame(width: 7, height: 7)
                            .opacity(hovered ? 0 : 1)
                            .padding(.trailing, DeckSidebarGeometry.rowTrailing + 1)
                            .accessibilityLabel("\(failedCommand.name) 没有启动")
                    }
                    DeckTabCloseButton(palette: palette, action: onClose)
                        .opacity(hovered ? 1 : 0)
                        .allowsHitTesting(hovered)
                        .padding(.trailing, DeckSidebarGeometry.closeTrailingInset)
                }
                .onHover { hovered = $0 }
            }
        }
        .padding(.horizontal, DeckSidebarGeometry.rowInset)
    }

    @ViewBuilder private var pendingTile: some View {
        if let failedCommand, !isLaunching {
            DeckProgramTileView(program: failedCommand.agent.command?.first ?? DeckProgramTile.program(forAgentName: failedCommand.agent.rawValue),
                                side: DeckSidebarGeometry.iconSide, palette: palette)
                .commandMark(failedCommand.name, tile: DeckSidebarGeometry.iconSide, ink: palette.fg, paper: palette.sidebarBg)
        } else {
            draftTile
        }
    }

    /// Drawn as the program tiles of the rows around it are (`DeckProgramTile.layout`): the
    /// same rounded rect, corner radius and glyph box, so its icon lines up with theirs.
    private var draftTile: some View {
        let layout = DeckProgramTile.layout(side: DeckSidebarGeometry.iconSide)
        let shape = RoundedRectangle(cornerRadius: layout.cornerRadius)
        return ZStack {
            shape
                .fill(isSelected ? palette.accentSoft : palette.pillBg)
                .overlay(shape.stroke(isSelected ? palette.accent.opacity(0.42) : palette.border, lineWidth: 0.65))
                .frame(width: layout.tile.width, height: layout.tile.height)
            if isLaunching {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.62)
                    .frame(width: layout.glyphBox.width, height: layout.glyphBox.height)
            } else {
                // Fitted as the tiles' glyphs are; a symbol's image has a margin of its own.
                Image(systemName: DeckSidebarSymbols.draft.name)
                    .resizable()
                    .fontWeight(DeckSidebarSymbols.draft.weight)
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(isSelected ? palette.accent : palette.fgTertiary)
                    .frame(width: layout.glyphBox.width, height: layout.glyphBox.height / 0.9)
            }
        }
        .frame(width: DeckSidebarGeometry.iconSide, height: DeckSidebarGeometry.iconSide)
    }
}

private struct DeckNewSessionHostPopover: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    @Binding var isPresented: Bool
    let onAddRemoteHost: () -> Void

    @State private var hoveredID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("选择主机新建 Session")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgTertiary)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 4)

            ForEach(store.hosts) { host in
                let hovered = hoveredID == host.id
                Button {
                    isPresented = false
                    _ = store.createNewSession(hostID: host.id)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: host.config.isLocal ? "laptopcomputer" : "globe")
                            .font(.system(size: 11.5))
                            .foregroundStyle(host.isConnected ? palette.fgSecondary : palette.fgTertiary)
                            .frame(width: 15)
                        Text(host.config.name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(host.isConnected ? palette.fg : palette.fgTertiary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if !host.isConnected {
                            Text("离线")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.fgTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(hovered ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveredID = $0 ? host.id : nil }
            }

            Divider()
                .padding(.vertical, 4)
                .padding(.horizontal, 6)

            Button {
                isPresented = false
                onAddRemoteHost()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "network")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 15)
                    Text("连接远端主机…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fg)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(hoveredID == "add-remote" ? palette.hoverBg : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveredID = $0 ? "add-remote" : nil }
        }
        .padding(6)
        .frame(width: 220)
        .background(palette.raisedBg)
    }
}

struct DeckSidebarThreadRowView: View, Equatable {
    /// Names the thread the callbacks act on. Two rows with the same key and the same visible
    /// values are interchangeable, so the row is skipped when its sidebar is rebuilt.
    let rowKey: String
    let title: String
    let agentName: String
    /// The tab's program (`claude`, `zsh`), for the terminal's icon; empty for a conversation
    /// with no terminal, which takes its agent's.
    var programName: String = ""
    /// The registered command its agent runs on, for the mark on the icon.
    var commandName: String? = nil
    let dirSuffix: String?
    let activity: DeckActivityState
    /// Set when only background work keeps the agent working (Claude Code waiting on subagents,
    /// a finished turn's background shells): the row shows the working dots, and this is what
    /// VoiceOver says for them (`DeckBackgroundWork.rowNote`).
    var backgroundNote: String? = nil
    /// The agent's to-do progress ("3/7") while its list has items left (`activity.todos`).
    var todoProgress: String? = nil
    /// While the agent waits for the user: its question or request, which the caption shows by
    /// turns with the title (`waitingCaption(activity:message:)`).
    var waitingMessage: String? = nil
    let isSelected: Bool
    let isUnread: Bool
    let isPinned: Bool
    let isRenaming: Bool
    @Binding var renameDraft: String
    let palette: DeckPalette
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCommitRename: () -> Void
    let onCancelRename: () -> Void

    @Environment(\.controlActiveState) private var controlActiveState
    @State private var hovered = false
    @State private var iconBounceOffset: CGFloat = 0
    @FocusState private var renameFocused: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        // A row being renamed is always rebuilt, exactly as before.
        !lhs.isRenaming && !rhs.isRenaming
            && lhs.rowKey == rhs.rowKey
            && lhs.title == rhs.title
            && lhs.agentName == rhs.agentName
            && lhs.programName == rhs.programName
            && lhs.commandName == rhs.commandName
            && lhs.dirSuffix == rhs.dirSuffix
            && lhs.activity == rhs.activity
            && lhs.backgroundNote == rhs.backgroundNote
            && lhs.todoProgress == rhs.todoProgress
            && lhs.waitingMessage == rhs.waitingMessage
            && lhs.isSelected == rhs.isSelected
            && lhs.isUnread == rhs.isUnread
            && lhs.isPinned == rhs.isPinned
            && lhs.palette.isDark == rhs.palette.isDark
    }

    /// Mark only a report the user has not seen (Blocked, Done or Error alike), never the tab
    /// on screen; a seen report leaves no mark.
    private var showsUnseenDot: Bool { isUnread && !isSelected }

    /// What a waiting row's caption shows by turns with its title: the agent's question or
    /// request, or Fugue's "Waiting for you" when it gave none. nil unless the agent waits.
    static func waitingCaption(activity: DeckActivityState, message: String?) -> String? {
        guard activity == .waiting_for_user else { return nil }
        return TabAttention.caption(message) ?? DeckActivityDetail.waitingForYou
    }

    /// Build 2275 keeps asking for a tab that waits or failed (`TabAttention`), unless the user is
    /// looking at it: the selected conversation of the window in front.
    static func asksForAttention(isSelected: Bool, windowInFront: Bool) -> Bool {
        !(isSelected && windowInFront)
    }

    private var asksForAttention: Bool {
        Self.asksForAttention(isSelected: isSelected, windowInFront: controlActiveState != .inactive)
    }

    /// The icon hops while the agent waits, and while its failure is unseen.
    static func hops(activity: DeckActivityState, isUnread: Bool, isSelected: Bool, windowInFront: Bool) -> Bool {
        guard asksForAttention(isSelected: isSelected, windowInFront: windowInFront) else { return false }
        return activity == .waiting_for_user || (activity == .error && isUnread && !isSelected)
    }

    /// A row shows the working dots while its agent works, and while only background work it
    /// started keeps it working (`backgroundNote`), as Fugue's tab rows do.
    static func showsWorkingDots(activity: DeckActivityState, backgroundNote: String?) -> Bool {
        activity == .working || backgroundNote != nil
    }

    /// The terminal's rule: the icon hops when the tab starts needing attention.
    private static func wantsAttention(_ activity: DeckActivityState) -> Bool {
        switch activity {
        case .done, .waiting_for_user, .error: return true
        default: return false
        }
    }

    private var icon: some View {
        // The terminal's tab icon: its tile for the program, so a tab looks the same in both apps.
        DeckProgramTileView(
            program: DeckProgramTile.tileProgram(programName: programName, agentName: agentName),
            side: DeckSidebarGeometry.iconSide,
            palette: palette
        )
            .commandMark(commandName, tile: DeckSidebarGeometry.iconSide, ink: palette.fg, paper: palette.sidebarBg)
            .overlay(alignment: .topLeading) {
                if showsUnseenDot {
                    // Measured at 2x: the dot's centre is 7 pt right of and 5 pt above the tile's
                    // centre, over its top-right corner.
                    DeckUnseenReportDot(dark: palette.isDark, failed: activity == .error)
                        .position(x: DeckSidebarGeometry.iconSide / 2 + 7, y: DeckSidebarGeometry.iconSide / 2 - 5)
                        .frame(width: DeckSidebarGeometry.iconSide, height: DeckSidebarGeometry.iconSide)
                }
            }
            .offset(y: iconBounceOffset)
            .animation(.interpolatingSpring(stiffness: 360, damping: 16), value: iconBounceOffset)
            .tabAttentionHop(active: Self.hops(activity: activity, isUnread: isUnread, isSelected: isSelected,
                                               windowInFront: controlActiveState != .inactive))
    }

    var body: some View {
        Group {
            if isRenaming {
                HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                    icon
                    TextField("对话标题", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: DeckSidebarGeometry.titleSize))
                        .foregroundStyle(palette.fg)
                        .focused($renameFocused)
                        .onSubmit { onCommitRename() }
                        .onExitCommand { onCancelRename() }
                        .onAppear { renameFocused = true }
                }
                .padding(.leading, DeckSidebarGeometry.rowLeading)
                .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                .frame(height: DeckSidebarGeometry.rowHeight)
                .background(palette.raisedBg, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.accent, lineWidth: 1))
            } else {
                // The terminal's row: title and directory share one 13 pt regular line; an
                // unselected row sits at 70 %, its directory at 60 % of that.
                // Background work alone (subagents, shells after the turn) shows the same dots.
                let working = Self.showsWorkingDots(activity: activity, backgroundNote: backgroundNote)
                let caption = Text(title).font(.system(size: DeckSidebarGeometry.titleSize))
                    + Text((dirSuffix?.isEmpty == false) ? " " + (dirSuffix ?? "") : "")
                        .font(.system(size: DeckSidebarGeometry.titleSize))
                        .foregroundColor(palette.fg.opacity(0.6))
                ZStack(alignment: .trailing) {
                    Button(action: onSelect) {
                        HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                            icon
                            TabAttentionCaption(message: asksForAttention ? waitingMessage : nil,
                                                font: .systemFont(ofSize: DeckSidebarGeometry.titleSize), color: palette.fg) {
                                DeckFadingTabCaption(text: caption)
                            }
                                .foregroundStyle(palette.fg)
                                .opacity(isSelected ? 1 : 0.7)
                            if isPinned {
                                DeckSidebarSymbols.rowPin.image
                                    .foregroundStyle(palette.fgTertiary)
                                    .frame(width: 11, height: 11)
                                    .accessibilityHidden(true)
                            }
                            if let todoProgress {
                                DeckTodoRowProgress(text: todoProgress, palette: palette, selected: isSelected)
                            }
                            if working {
                                // The dots are drawn in Close's slot (below); this keeps the caption's room.
                                Color.clear
                                    .frame(width: DeckWorkingDotsNSView.contentSize.width, height: 10)
                                    .accessibilityHidden(true)
                            }
                            // The room Close takes, kept in both hover states.
                            Color.clear.frame(width: 9.5, height: 9.5).accessibilityHidden(true)
                        }
                        .padding(.leading, DeckSidebarGeometry.rowLeading)
                        .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: DeckSidebarGeometry.rowHeight)
                        .clipped()
                        .modifier(DeckSidebarRowSurface(selected: isSelected, hovered: hovered, palette: palette))
                    }
                    .buttonStyle(.plain)

                    // A working tab's dots sit where Close appears; the hovered row shows only Close.
                    if working {
                        DeckWorkingDots(color: palette.fg, paused: hovered)
                            .frame(width: DeckSidebarGeometry.closeSide, height: DeckSidebarGeometry.closeSide)
                            .opacity(hovered ? 0 : 1)
                            .allowsHitTesting(false)
                            .accessibilityLabel(backgroundNote ?? "")
                            .accessibilityHidden(backgroundNote == nil)
                            .padding(.trailing, DeckSidebarGeometry.closeTrailingInset)
                    }
                    DeckTabCloseButton(palette: palette, action: onClose)
                        .opacity(hovered ? 1 : 0)
                        .allowsHitTesting(hovered)
                        .padding(.trailing, DeckSidebarGeometry.closeTrailingInset)
                }
                .onHover { hovered = $0 }
            }
        }
        .padding(.horizontal, DeckSidebarGeometry.rowInset)
        .onChange(of: activity) { old, new in
            guard Self.wantsAttention(new), new != old, DeckSidebarGeometry.motion != nil else { return }
            // Animated by the icon's own `.animation`, never `withAnimation`: the change lands in
            // the update that brings the tab's new transcript, and an animated transaction there
            // also animated the conversation's lazy stack, whose end then swung for half a second
            // after a switch to a tab whose agent had just failed (it showed as a jump).
            iconBounceOffset = -3.5
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                iconBounceOffset = 0
            }
        }
    }
}
