import FugueSettingsUI
import SwiftUI

/// One of the Activity list's groups and its rows, top to bottom.
struct DeckActivitySection: Identifiable {
    let group: DeckActivityGroup
    var rows: [DeckActivityRow]
    var id: String { group.rawValue }
}

/// A row of the Activity list: an agent's terminal tab (a pane of a split tab), or one of Deck's
/// own threads (which stands for its linked tab, where it has one), with what its second line
/// shows.
struct DeckActivityRow: Identifiable {
    enum Source {
        case window(hostID: String, session: DeckSessionSnapshot, window: DeckWindowSnapshot)
        case appThread(DeckAppServerThreadSummary)
    }

    let source: Source
    let group: DeckActivityGroup
    /// The session the row belongs to, shown under its title (Fugue's `workspaceName`).
    let sessionName: String
    /// Since when the row has been in its group.
    let since: Date

    /// The key the selection, the unread set and the activity map name the row by.
    var id: String {
        switch source {
        case .window(let hostID, let session, let window):
            return DeckStore.threadKey(hostID: hostID, sessionID: session.session_id, windowID: window.window_id)
        case .appThread(let thread):
            return thread.id
        }
    }

    /// The second line's left side: the session, or "Waiting for you" for a blocked row.
    var line: String { DeckActivityDetail.line(group: group, session: sessionName) }

    func age(now: Date = Date()) -> String { DeckActivityDetail.age(since: since, now: now) }
}

/// Fugue's Activity colours (`ActivityGroupBadge`).
enum DeckActivityGroupBadge {
    static let blocked = Color(.sRGB, red: 183 / 255, green: 80 / 255, blue: 86 / 255)
}

extension DeckSidebarView {
    /// Fugue's Activity list (`WorkspaceView.priorityGroups`) over Deck's agents: every host's
    /// sessions in the session list's order (this Mac's and every remote host's alike,
    /// with no host sections, as Fugue shows none there), each tab filed under the first group
    /// its state reports. A muted tab, a new tab with no agent yet and an idle agent are not listed.
    ///
    /// The groups follow the rows' states only: selecting a row, or the seen report that follows,
    /// leaves every row where it was; a row moves when its agent's state changes.
    static func activitySections(store: DeckStore) -> [DeckActivitySection] {
        let query = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var buckets: [DeckActivityGroup: [DeckActivityRow]] = [:]

        func threadMatches(_ thread: DeckAppServerThreadSummary) -> Bool {
            query.isEmpty
                || thread.displayTitle.lowercased().contains(query)
                || thread.projectName.lowercased().contains(query)
                || thread.cwd.lowercased().contains(query)
        }
        func add(_ thread: DeckAppServerThreadSummary, session: String) {
            guard threadMatches(thread) else { return }
            let activity = store.threadActivityByKey[thread.id] ?? (thread.isWorking ? .working : .idle)
            guard let group = DeckActivityGroup.classify(activity) else { return }
            let reported = group == .working ? store.workingSinceByThread[thread.id] : nil
            let since = store.activitySince(forKey: thread.id, group: group, reported: reported)
            buckets[group, default: []].append(DeckActivityRow(source: .appThread(thread), group: group, sessionName: session, since: since))
        }

        for host in store.hosts {
            if host.config.isLocal {
                for thread in store.unassignedLinkedAppServerThreads { add(thread, session: DeckStore.deckTerminalSessionLabel) }
            }
            for session in host.sessions {
                // The session list's search: a session that matches lists every tab of its own.
                let sessionMatches = query.isEmpty
                    || session.displayName.lowercased().contains(query)
                    || session.cwd.lowercased().contains(query)
                    || (session.host_name?.lowercased().contains(query) ?? false)
                let threads = host.config.isLocal
                    ? store.linkedAppServerThreads(forSessionID: session.session_id, isDeckSession: session.isDeckManagedSession)
                    : []
                let rows = groupRows(
                    windows: session.windows,
                    linkedThreads: threads,
                    linkedWindowIDs: store.linkedTerminalByAppServerKey.mapValues(\.windowID),
                    fugueWindowOrder: store.fugueWindowOrder(hostID: host.id, sessionID: session.session_id),
                    pendingTabs: []
                )
                for row in rows {
                    switch row {
                    case .appThread(let thread):
                        add(thread, session: session.displayName)
                    case .window(let window):
                        // Fugue leaves a muted tab out of Activity.
                        guard window.muted != true else { continue }
                        guard sessionMatches || window.displayLabel.lowercased().contains(query) else { continue }
                        let key = DeckStore.threadKey(hostID: host.id, sessionID: session.session_id, windowID: window.window_id)
                        let block = window.activeAgentBlock ?? window.focusedBlock
                        let activity = store.threadActivityByKey[key] ?? block?.statusActivity ?? .idle
                        let group: DeckActivityGroup
                        let since: Date
                        if let server = store.serverActivityByKey[key], server.deckState == activity {
                            // The server files the tab (its rollup) and says since when.
                            guard let filed = server.activityGroup else { continue }
                            group = filed
                            since = server.since
                        } else {
                            let background = store.backgroundWork(forThreadKey: key, block: block)
                            guard let classified = DeckActivityGroup.classify(activity, background: background) else { continue }
                            group = classified
                            // As Fugue: the newest report of the group's state, kept while the row stays.
                            let newest = block?.statuses.values
                                .filter { DeckActivityGroup.of(recordState: $0.state) == group && $0.updated_at_ms > 0 }
                                .map(\.updated_at_ms).max()
                            let reported = newest.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                                ?? (group == .working ? store.workingSinceByThread[key] : nil)
                            since = store.activitySince(forKey: key, group: group, reported: reported)
                        }
                        buckets[group, default: []].append(DeckActivityRow(
                            source: .window(hostID: host.id, session: session, window: window),
                            group: group, sessionName: session.displayName, since: since
                        ))
                    case .pendingTab:
                        continue
                    }
                }
            }
        }
        return DeckActivityGroup.allCases.compactMap { group in
            buckets[group].map { DeckActivitySection(group: group, rows: $0) }
        }
    }

    /// The Activity list's rows, top to bottom, by the key the selection names them with, the
    /// group each is under and whether it is highlighted; the rows of a folded group are left out.
    static func listedActivityRows(store: DeckStore) -> [(key: String, group: DeckActivityGroup, selected: Bool)] {
        activitySections(store: store).flatMap { section -> [(key: String, group: DeckActivityGroup, selected: Bool)] in
            guard !store.collapsedActivityGroups.contains(section.group) else { return [] }
            return section.rows.map { row in
                switch row.source {
                case .appThread(let thread):
                    return (row.id, section.group, store.selectedAppServerThreadKey == thread.id)
                case .window(let hostID, let session, let window):
                    let selected = store.selectedAppServerThreadKey == nil && store.selectedPendingTabID == nil
                        && store.selectedHostID == hostID && store.selectedSessionID == session.session_id
                        && store.selectedWindowID == window.window_id
                    return (row.id, section.group, selected)
                }
            }
        }
    }
}

/// Fugue's Activity row (`TabPill` with a `TabActivityDetail`, Build 1758's priority view): 46 pt
/// high, the agent's tile, then the title (12 pt, medium when selected) over the session name or
/// "Waiting for you" (11 pt medium at half the foreground) with the age on the right (at 42 %).
/// A working row (also one kept working by background work alone) carries its dots at the end of
/// the title line, and Close takes their place under the pointer; other rows show Close at the
/// row's end. The unseen dot sits on the tile, as in Deck's other rows.
struct DeckSidebarActivityRowView: View, Equatable {
    static let rowHeight: CGFloat = 46

    let rowKey: String
    let title: String
    let agentName: String
    /// The registered command its agent runs on, for the mark on the icon.
    var commandName: String? = nil
    let line: String
    let age: String
    let group: DeckActivityGroup
    let activity: DeckActivityState
    /// What the dots stand for when only background work keeps the agent working (VoiceOver).
    var backgroundNote: String? = nil
    /// The agent's to-do progress ("3/7") while its list has items left (`activity.todos`).
    var todoProgress: String? = nil
    let isSelected: Bool
    let isUnread: Bool
    let palette: DeckPalette
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovered = false
    @State private var iconBounceOffset: CGFloat = 0

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rowKey == rhs.rowKey
            && lhs.title == rhs.title
            && lhs.agentName == rhs.agentName
            && lhs.commandName == rhs.commandName
            && lhs.line == rhs.line
            && lhs.age == rhs.age
            && lhs.group == rhs.group
            && lhs.activity == rhs.activity
            && lhs.backgroundNote == rhs.backgroundNote
            && lhs.todoProgress == rhs.todoProgress
            && lhs.isSelected == rhs.isSelected
            && lhs.isUnread == rhs.isUnread
            && lhs.palette.isDark == rhs.palette.isDark
    }

    /// The working dots' slot on the title line.
    private var showsIndicator: Bool { group == .working }

    private var indicator: some View {
        DeckWorkingDots(color: palette.fg, paused: hovered)
            .frame(width: DeckWorkingDotsNSView.contentSize.width, height: DeckWorkingDotsNSView.contentSize.height)
            .accessibilityLabel(backgroundNote ?? "")
            .accessibilityHidden(backgroundNote == nil)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: onSelect) {
                HStack(spacing: DeckSidebarGeometry.captionSpacing) {
                    DeckAgentIconView(agentName: agentName, style: .tile, size: DeckSidebarGeometry.iconSide, palette: palette)
                        .commandMark(commandName, tile: DeckSidebarGeometry.iconSide, ink: palette.fg, paper: palette.sidebarBg)
                        .overlay(alignment: .topLeading) {
                            if isUnread && !isSelected {
                                DeckUnseenReportDot(dark: palette.isDark)
                                    .position(x: DeckSidebarGeometry.iconSide / 2 + 7, y: DeckSidebarGeometry.iconSide / 2 - 5)
                                    .frame(width: DeckSidebarGeometry.iconSide, height: DeckSidebarGeometry.iconSide)
                            }
                        }
                        .offset(y: iconBounceOffset)
                        .animation(.interpolatingSpring(stiffness: 360, damping: 16), value: iconBounceOffset)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                                .foregroundStyle(palette.fg)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if showsIndicator {
                                Spacer(minLength: 0)
                                indicator.opacity(hovered ? 0 : 1)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(line)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fg.opacity(0.5))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            if let todoProgress {
                                DeckTodoRowProgress(text: todoProgress, palette: palette, selected: isSelected)
                            }
                            Text(age)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fg.opacity(0.42))
                                .lineLimit(1)
                        }
                    }
                    .padding(.trailing, 2.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, DeckSidebarGeometry.rowLeading)
                .padding(.trailing, DeckSidebarGeometry.rowTrailing)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.rowHeight)
                .clipped()
                .modifier(DeckSidebarRowSurface(selected: isSelected, hovered: hovered, palette: palette))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(line), \(age)" + (todoProgress.map { "，待办 \($0)" } ?? ""))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            // Close: in the working indicator's place on a working row (Fugue puts it there,
            // centred on the dots), at the row's end otherwise.
            DeckTabCloseButton(palette: palette, action: onClose)
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
                .padding(.trailing, showsIndicator ? Self.closeTrailingOnTitleLine : DeckSidebarGeometry.closeTrailingInset)
                .offset(y: showsIndicator ? Self.titleLineOffset : 0)
        }
        .onHover { hovered = $0 }
        .padding(.horizontal, DeckSidebarGeometry.rowInset)
        .onChange(of: activity) { old, new in
            guard new != old, [.done, .waiting_for_user, .error].contains(new), DeckSidebarGeometry.motion != nil else { return }
            iconBounceOffset = -3.5
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { iconBounceOffset = 0 }
        }
    }

    /// Close centred on the dots: the dots end 2.5 pt inside the row's trailing padding.
    static var closeTrailingOnTitleLine: CGFloat {
        DeckSidebarGeometry.rowTrailing + 2.5 + DeckWorkingDotsNSView.contentSize.width / 2 - DeckSidebarGeometry.closeSide / 2
    }

    /// The title line's centre above the row's: half the second line and the 2 pt between them.
    static let titleLineOffset: CGFloat = -8
}
