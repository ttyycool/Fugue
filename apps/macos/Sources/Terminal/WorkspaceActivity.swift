import AppKit
import Combine
import FugueStatusGlyphs
import SwiftUI

/// A live projection of existing local panes, not an activity history or session store.
final class WorkspaceActivityList: ObservableObject {
    @Published private(set) var panes: [TerminalPane] = []
    /// A report that arrived out of view and has not been on screen since. Build 1853
    /// marks the Activity button only for these; seen or idle entries leave it plain.
    @Published private(set) var hasUnseen = false
    @Published private(set) var statusRevision: UInt64 = 0
    private let tracksStatusUpdates: Bool
    private var lastStatuses: [(UUID, [String: ProgramStatus])] = []
    private var sources: [TerminalPane] = []
    private var observations: Set<AnyCancellable> = []
    private var includeIdle=false

    init(tracksStatusUpdates: Bool = false) {
        self.tracksStatusUpdates = tracksStatusUpdates
    }

    func bind(_ panes: [TerminalPane],includeIdle:Bool=false) {
        observations.removeAll()
        sources = panes
        self.includeIdle=includeIdle
        refresh()
        for pane in panes {
            // Published emits before storage. Recompute after the status update,
            // without repainting activity for search/cwd/background changes.
            pane.$statuses.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refresh()
            }.store(in: &observations)
            pane.$tabActivityPreferences.dropFirst().receive(on:DispatchQueue.main).sink{[weak self]_ in self?.refresh()}.store(in:&observations)
            pane.$seenStatusKeys.dropFirst().receive(on:DispatchQueue.main).sink{[weak self]_ in self?.refresh()}.store(in:&observations)
            pane.$serverActivity.dropFirst().receive(on:DispatchQueue.main).sink{[weak self]_ in self?.refresh()}.store(in:&observations)
        }
    }
    private func refresh() {
        let next = sources.filter { pane in !pane.isClosed && pane.activityProcessRecords.values.contains{pane.tabActivityPreferences.enables($0.state) && (includeIdle || $0.state != 0)} }
        let panesChanged = panes.count != next.count || !zip(panes, next).allSatisfy(===)
        if panesChanged { panes = next }
        if tracksStatusUpdates {
            let snapshot = next.map { ($0.id, $0.activityProcessRecords) }
            let statusesChanged = snapshot.count != lastStatuses.count ||
                !zip(snapshot, lastStatuses).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            if statusesChanged {
                lastStatuses = snapshot
                if !panesChanged { statusRevision &+= 1 }
            }
        }
        let unseen = sources.contains { !$0.isClosed && $0.unseenStatus != nil }
        if hasUnseen != unseen { hasUnseen = unseen }
    }
}

struct WorkspaceActivityButton: View {
    @ObservedObject var model: WorkspaceModel
    var admitted: () -> Bool = { true }
    @StateObject private var activity = WorkspaceActivityList()
    // Every open session's panes: the Activity list and its dot span sessions.
    private var sources: [TerminalPane] {
        model.sessionStore.sessions.flatMap { session in session.tabs.flatMap(\.paneIDs).compactMap { session.panes[$0] } }
    }

    /// Build 1853 picks between "Show Activity" and "Hide Activity" for the eye (the pair sits
    /// side by side in its binary, as "Show Sidebar" / "Hide Sidebar" do for the sidebar
    /// button), so the eye keeps a tip while the list is shown.
    static func shortcutTipTitle(shown: Bool) -> String { shown ? "Hide Activity" : "Show Activity" }

    private var shortcutTip: ShortcutTip {
        ShortcutTip(Self.shortcutTipTitle(shown: model.activityShown), actionID: "activity", fallback: "⌘.", controller: model.shortcutController)
    }

    var body: some View {
        ChromeButton("eye", "Activity", size: 13, hitSize: model.tabStyle.isSidebar ? 30 : 32, selected: model.activityShown, hover: model.tabStyle.isSidebar ? .circle(diameter: 28, opacity: 0.075) : .circle(diameter: 32, opacity: 0.05), tip: shortcutTip, contextMenu: {
            WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .activity)
        }) { if admitted() { model.toggleActivity() } }
            .overlay {
                // Build 1853: only unseen reports mark the button, and not while the list shows.
                // Measured at 2x: the tile's dot, its centre 7.5 pt right of and 4.5 pt above
                // the eye's, over the glyph's top-right corner.
                if activity.hasUnseen && !model.activityShown {
                    UnseenReportDot(dark: model.dark).offset(x: 7.5, y: -4.5).allowsHitTesting(false)
                }
            }
            .accessibilityValue(model.activityShown ? "On" : "Off")
            .popover(isPresented: Binding(get: { !model.tabStyle.isSidebar && model.showActivity }, set: { model.showActivity = $0 }), arrowEdge: .bottom) {
                WorkspaceActivityView(model: model)
            }
            .onAppear { activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses) }
            .onChange(of: sources.map(\.id)) { _, _ in activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses) }
            .onChange(of:model.notifications.includeIdleProcesses){_,_ in activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses)}
    }
}

struct WorkspaceActivityEntry:Identifiable {
    let id:String
    let tab:UUID
    let pane:TerminalPane
    let statuses:[ProgramStatus]
    let label:String?
    /// A tab rolled up from fugue-server's activity: `statuses` are its blocks' activity records,
    /// best first (D3 order), and the row's age is the best block's.
    var fromServerActivity = false
}
enum WorkspaceActivityProjection {
    static func entries(tabs:[WorkspaceTab],panes:[UUID:TerminalPane],preferences:NotificationPreferences)->[WorkspaceActivityEntry] {
        tabs.flatMap{tab -> [WorkspaceActivityEntry]in
            let live=tab.paneIDs.compactMap{panes[$0]}.filter{!$0.isClosed}
            if !preferences.showProcessesInActivity, live.contains(where:\.usesServerActivity) {
                return serverActivityEntry(tab:tab,panes:live,preferences:preferences).map{[$0]} ?? []
            }
            let records=tab.paneIDs.compactMap{panes[$0]}.filter{!$0.isClosed}.flatMap{pane in pane.activityProcessRecords.values.filter{preferences.includesInActivity($0.state)}.sorted{$0.priority==$1.priority ? $0.id<$1.id:$0.priority<$1.priority}.map{(pane,$0)}}
            guard !records.isEmpty else{return []}
            if preferences.showProcessesInActivity{return records.map{pane,status in WorkspaceActivityEntry(id:tab.id.uuidString+"/"+pane.id.uuidString+"/"+status.id,tab:tab.id,pane:pane,statuses:[status],label:status.label ?? tab.label)}}
            return [WorkspaceActivityEntry(id:tab.id.uuidString,tab:tab.id,pane:panes[tab.focused] ?? records[0].0,statuses:records.map{$0.1},label:tab.label)]
        }
    }

    /// One row per tab from the server's activity (D2): the rollup's best block is the row's
    /// pane and state; the other blocks' activity follows it, in the canonical order (D3).
    static func serverActivityEntry(tab:WorkspaceTab,panes:[TerminalPane],preferences:NotificationPreferences)->WorkspaceActivityEntry? {
        guard let best=ServerActivityRollup.best(panes,include:{preferences.includesInActivity($0)}) else{return nil}
        let ranked=panes.compactMap{pane->(TerminalPane,ProgramStatus,Int)? in
            guard let status=pane.activityStatus,let activity=pane.serverActivity,preferences.includesInActivity(status.state) else{return nil}
            return (pane,status,activity.groupRank)
        }
        guard let first=ranked.first(where:{$0.0===best.pane}) else{return nil}
        let rest=ranked.filter{$0.0 !== best.pane}.sorted{$0.2<$1.2}
        return WorkspaceActivityEntry(id:tab.id.uuidString,tab:tab.id,pane:best.pane,statuses:([first]+rest).map{$0.1},label:tab.label,fromServerActivity:true)
    }
}

/// Build 1758's Activity panel (horizontal tabs): processes grouped under
/// Blocked / Failed / Working / Done, two-line rows (title; session and age)
/// with the selection in the accent, a Filter field at the bottom, and the
/// selected row's tab card beside the panel.
struct WorkspaceActivityView: View {
    @ObservedObject var model: WorkspaceModel
    @StateObject private var activity = WorkspaceActivityList(tracksStatusUpdates: true)
    @State private var selectedID:String?
    @State private var scrollRequest = 0
    @State private var filter = ""
    @State private var card = TabHoverCardController()
    @State private var cardRow: String?
    private var sources: [TerminalPane] { model.tabs.flatMap(\.paneIDs).compactMap { model.panes[$0] } }
    private var theme: TerminalTheme { TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance) }
    private var allEntries:[WorkspaceActivityEntry]{WorkspaceActivityProjection.entries(tabs:model.tabs,panes:Dictionary(uniqueKeysWithValues:activity.panes.map{($0.id,$0)}),preferences:model.notifications)}
    private var entries:[WorkspaceActivityEntry] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = query.isEmpty ? allEntries : allEntries.filter { ($0.label ?? $0.pane.title).localizedCaseInsensitiveContains(query) || model.workspaceName.localizedCaseInsensitiveContains(query) || $0.pane.displayPath.localizedCaseInsensitiveContains(query) }
        return groups(matching).flatMap(\.entries)
    }
    private func state(_ entry: WorkspaceActivityEntry) -> ProgramActivityState? {
        if entry.fromServerActivity { return entry.statuses.first.flatMap { ProgramActivityState(status: $0.state) } }
        return entry.statuses.sorted { $0.priority == $1.priority ? $0.id < $1.id : $0.priority < $1.priority }.lazy.compactMap { ProgramActivityState(status: $0.state) }.first
    }
    private func groups(_ list: [WorkspaceActivityEntry]) -> [(title: String, entries: [WorkspaceActivityEntry])] {
        WorkspaceModel.activityPriorityGroups.compactMap { group in
            let members = list.filter { (state($0) ?? .done) == group.state }
            return members.isEmpty ? nil : (group.title, members)
        }
    }
    private func age(_ entry: WorkspaceActivityEntry) -> String {
        if entry.fromServerActivity { return TabActivityDetail.age(since: entry.statuses.first?.since ?? Date()) }
        return TabActivityDetail.age(since: entry.statuses.map(\.since).max() ?? Date())
    }

    var body: some View {
        let all = allEntries
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = query.isEmpty ? all : all.filter {
            ($0.label ?? $0.pane.title).localizedCaseInsensitiveContains(query)
                || model.workspaceName.localizedCaseInsensitiveContains(query)
                || $0.pane.displayPath.localizedCaseInsensitiveContains(query)
        }
        let grouped = groups(matching)
        let visibleCount = grouped.reduce(0) { $0 + $1.entries.count }
        let visibleIDs = grouped.flatMap { $0.entries.map(\.id) }
        VStack(alignment: .leading, spacing: 0) {
            if visibleCount == 0 {
                Text(L(all.isEmpty ? "No processes are reporting activity" : "No matching processes")).font(.system(size: 12)).foregroundStyle(theme.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(grouped, id: \.title) { group in
                                Text(L(group.title)).font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(theme.foreground.opacity(0.5))
                                    .padding(.horizontal, 12).frame(height: 26, alignment: .center)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(group.entries) { entry in
                                    let canClosePane = (model.tabs.first(where: { $0.id == entry.tab })?.paneIDs.count ?? 0) > 1 || model.tabs.count > 1
                                    ActivityTabRow(
                                        pane: entry.pane, statuses: entry.statuses, ordered: entry.fromServerActivity, label: entry.label,
                                        session: model.workspaceName, age: age(entry), dark: model.dark,
                                        selected: selectedID == entry.id,
                                        includeIdle: model.notifications.includeIdleProcesses,
                                        canClose: canClosePane,
                                        select: { card.dismissImmediately(); model.selectActivityTab(entry.tab, pane: entry.pane.id) },
                                        close: { model.closePaneInTab(entry.tab, pane: entry.pane.id) },
                                        hover: { inside, row, window in
                                            if inside {
                                                selectedID = entry.id; cardRow = entry.id
                                                card.updateHover(tabID: entry.tab, screenRect: row, style: .right, window: window, model: model, activityPanel: true)
                                            } else if cardRow == entry.id, !row.contains(NSEvent.mouseLocation) {
                                                // SwiftUI re-sends exit/enter when a row redraws as selected;
                                                // only a real departure folds the card.
                                                cardRow = nil
                                                card.updateHover(tabID: nil, screenRect: row, style: .right, window: window, model: model, activityPanel: true)
                                            }
                                        }
                                    ).id(entry.id)
                                }
                            }
                        }
                    }.onChange(of: scrollRequest) { _, _ in
                        if let id = selectedID { proxy.scrollTo(id) }
                    }
                }.frame(height: min(360, CGFloat(grouped.count) * 26 + CGFloat(visibleCount) * 44))
            }
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 14, weight: .medium)).foregroundStyle(theme.secondary)
                TextField("Filter", text: $filter).textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(theme.foreground)
                    .accessibilityIdentifier("fugue-activity-filter")
            }
            .padding(.horizontal, 8).frame(height: 30)
            .background(Capsule().fill(theme.foreground.opacity(0.05)))
            .padding(.top, 6)
            .contextMenu {
                Toggle("Include idle processes", isOn: Binding(get: { model.notifications.includeIdleProcesses }, set: { var next = model.notifications; next.includeIdleProcesses = $0; model.notifications = next }))
                Toggle("Show each process in tabs", isOn: Binding(get: { model.notifications.showProcessesInActivity }, set: { var next = model.notifications; next.showProcessesInActivity = $0; model.notifications = next }))
            }
        }.padding(.horizontal, 5).padding(.top, 4).padding(.bottom, 5).frame(width: 300).fixedSize(horizontal: false, vertical: true)
            .background(theme.raisedSurface)
            .accessibilityElement(children: .contain).accessibilityLabel("Activity")
            .background(ActivityKeyboard(move: moveSelection, choose: chooseSelection,
                                         dismiss: { model.showActivity = false }))
            .onAppear { activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses);selectedID=entries.first?.id }
            .onDisappear { card.dismissImmediately() }
            .onChange(of: sources.map(\.id)) { _, _ in activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses) }
            .onChange(of:model.notifications.includeIdleProcesses){_,_ in activity.bind(sources,includeIdle:model.notifications.includeIdleProcesses)}
            .onChange(of: visibleIDs) { _, ids in
                if selectedID.map({ ids.contains($0) }) != true {
                    selectedID = ids.first
                    scrollRequest += 1
                }
            }
            .onExitCommand { model.showActivity = false }
    }
    private func moveSelection(_ direction: Int) {
        let ids = entries.map(\.id)
        guard !ids.isEmpty else { selectedID = nil; return }
        let index = selectedID.flatMap { ids.firstIndex(of: $0) } ?? 0
        selectedID = ids[max(0, min(ids.count - 1, index + direction))]
        scrollRequest += 1
    }
    private func chooseSelection() {
        if let entry=entries.first(where:{$0.id==(selectedID ?? entries.first?.id)}){model.selectActivityTab(entry.tab,pane:entry.pane.id)}
    }
}

private struct ActivityTabRow: View {
    @ObservedObject var pane: TerminalPane
    var statuses: [ProgramStatus]
    /// A server-activity row's statuses come best first (D3); a legacy row's are re-sorted.
    var ordered = false
    var label: String?
    var session: String
    var age: String
    var dark: Bool
    var selected: Bool
    var includeIdle=false
    var canClose = false
    var select: () -> Void
    var close: () -> Void = {}
    var hover: (Bool, NSRect, NSWindow?) -> Void = { _, _, _ in }
    @State private var hovering = false
    @State private var anchor = ScreenAnchor()
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    private var theme: TerminalTheme { TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance) }
    private var status: ProgramStatus? {
        let shown = statuses.filter { includeIdle || $0.state != 0 }
        return ordered ? shown.first : shown.sorted { $0.priority == $1.priority ? $0.id < $1.id : $0.priority < $1.priority }.first
    }
    /// "3/7" while the agent's to-do list has items left.
    private var todoProgress: String? { pane.serverActivity?.todos?.rowProgressText }
    private var statusText: String {
        guard let status else { return "" }
        let extra = statuses.filter { includeIdle || $0.state != 0 }.count - 1
        return status.stateLabel + (extra > 0 ? " +\(extra)" : "")
    }
    var body: some View {
        let text = selected ? theme.accentOnSolid : theme.foreground
        ZStack(alignment: .trailing) {
            Button(action: select) {
                HStack(spacing: 9) {
                    ProgramIconStack(panes: [pane], count: 1, dark: dark)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label ?? pane.title).font(.system(size: 13)).foregroundStyle(text).lineLimit(1).truncationMode(.tail)
                        HStack(spacing: 6) {
                            Text(session).font(.system(size: 11, weight: .medium)).lineLimit(1)
                            Spacer(minLength: 4)
                            // The agent's to-do progress ("3/7"), while items are left (`activity.todos`).
                            if let todoProgress {
                                ActivityTodoProgress(text: todoProgress, color: selected ? theme.accentOnSolid : theme.foreground)
                                    .opacity(hovering && canClose ? 0 : 1)
                            }
                            Text(age).font(.system(size: 11, weight: .medium)).opacity(hovering && canClose ? 0 : 1)
                        }.foregroundStyle(selected ? theme.accentOnSolid.opacity(0.8) : theme.foreground.opacity(0.5))
                    }
                }.padding(.horizontal, 10).frame(height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("\(label ?? pane.title), \(statusText)" + (todoProgress.map { ", " + L(format: "%@ to-dos done", $0) } ?? ""))
                .accessibilityAddTraits(selected ? .isSelected : [])
            if canClose {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(selected ? theme.accentOnSolid : theme.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .shortcutTip(ShortcutTip("Close Pane"), enabled: hovering)
                .accessibilityLabel("Close Pane")
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .padding(.trailing, 6)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? theme.accentSolid : .clear))
        .background(ScreenAnchorReader(anchor: anchor))
        .onHover { inside in
            hovering = inside
            hover(inside, anchor.screenRect, anchor.view?.window)
        }
        .resetHoverOnInterruption($hovering) { hover(false, .zero, nil) }
    }
}

/// An Activity row's to-do progress: a small checklist mark and "3/7", in the row's quiet ink.
struct ActivityTodoProgress: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "checklist").font(.system(size: 9, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .medium).monospacedDigit())
        }
        .foregroundStyle(color.opacity(0.62))
        .fixedSize()
        .accessibilityIdentifier("fugue-activity-todo-progress")
    }
}

/// Lets a SwiftUI row hand its screen rectangle to AppKit presenters.
final class ScreenAnchor {
    weak var view: NSView?
    var screenRect: NSRect {
        guard let view, let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

struct ScreenAnchorReader: NSViewRepresentable {
    let anchor: ScreenAnchor
    func makeNSView(context: Context) -> NSView { let view = NSView(); anchor.view = view; return view }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}

private struct ActivityKeyboard: NSViewRepresentable {
    var move: (Int) -> Void
    var choose: () -> Void
    var dismiss: () -> Void
    func makeNSView(context: Context) -> ActivityKeyboardView { ActivityKeyboardView() }
    func updateNSView(_ view: ActivityKeyboardView, context: Context) {
        view.move = move; view.choose = choose; view.dismiss = dismiss
    }
}

final class ActivityKeyboardView: NSView {
    var move: (Int) -> Void = { _ in }
    var choose: () -> Void = {}
    var dismiss: () -> Void = {}
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            window.makeFirstResponder(self)
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.charactersIgnoringModifiers == "." { dismiss(); return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            super.keyDown(with: event); return
        }
        switch event.keyCode {
        case 125: move(1)
        case 126: move(-1)
        case 36, 76: choose()
        case 53: dismiss()
        default: super.keyDown(with: event)
        }
    }
}
