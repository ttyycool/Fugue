import AppKit
import Combine
import FugueCodingAgents
import SwiftUI
import FugueControlProtocol

enum SplitAxis: String, Codable, Sendable { case columns, rows }

enum PaneDirection: String, CaseIterable, Sendable {
    case left, right, up, down

    var axis: SplitAxis { self == .left || self == .right ? .columns : .rows }
    var insertsBefore: Bool { self == .left || self == .up }
    var label: String { rawValue.capitalized }
    var keyEquivalent: String {
        switch self {
        case .left: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case .right: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case .up: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case .down: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        }
    }
}

indirect enum PaneLayout: Equatable, Sendable {
    case terminal(UUID)
    case split(UUID, SplitAxis, Double, PaneLayout, PaneLayout)

    var dividerIDs: [UUID] {
        guard case .split(let id, _, _, let first, let second) = self else { return [] }
        return [id] + first.dividerIDs + second.dividerIDs
    }

    var panes: [UUID] {
        switch self {
        case .terminal(let id): return [id]
        case .split(_, _, _, let first, let second): return first.panes + second.panes
        }
    }

    func replacing(_ pane: UUID, with replacement: PaneLayout) -> PaneLayout {
        switch self {
        case .terminal(let id): return id == pane ? replacement : self
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id, axis, ratio, first.replacing(pane, with: replacement), second.replacing(pane, with: replacement))
        }
    }

    func removing(_ pane: UUID) -> PaneLayout? {
        switch self {
        case .terminal(let id): return id == pane ? nil : self
        case .split(let id, let axis, let ratio, let first, let second):
            let left = first.removing(pane), right = second.removing(pane)
            if let left, let right { return .split(id, axis, ratio, left, right) }
            return left ?? right
        }
    }

    func swapping(_ a: UUID, _ b: UUID) -> PaneLayout {
        switch self {
        case .terminal(let id): return .terminal(id == a ? b : id == b ? a : id)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id, axis, ratio, first.swapping(a, b), second.swapping(a, b))
        }
    }

    func resizing(_ divider: UUID, ratio: Double, limits: ClosedRange<Double> = PaneGeometry.preferredRatios) -> PaneLayout {
        switch self {
        case .terminal: return self
        case .split(let id, let axis, let oldRatio, let first, let second):
            return .split(
                id,
                axis,
                id == divider ? min(limits.upperBound, max(limits.lowerBound, ratio)) : oldRatio,
                first.resizing(divider, ratio: ratio, limits: limits),
                second.resizing(divider, ratio: ratio, limits: limits)
            )
        }
    }

    func dividerRatio(_ divider: UUID) -> Double? {
        switch self {
        case .terminal: return nil
        case .split(let id, _, let ratio, let first, let second):
            return id == divider ? ratio : first.dividerRatio(divider) ?? second.dividerRatio(divider)
        }
    }

    private func regionCount(along axis: SplitAxis) -> Int {
        if case .split(_, axis, _, let first, let second) = self {
            return first.regionCount(along: axis) + second.regionCount(along: axis)
        }
        return 1
    }

    /// Build 1853 autobalance: "Evens out a tab's panes when one opens or closes.
    /// Dragged dividers stay put" — `keeping` lists dividers the user resized.
    func balanced(keeping pinned: Set<UUID> = []) -> PaneLayout {
        guard case .split(let id, let axis, let ratio, let first, let second) = self else { return self }
        let a = first.regionCount(along: axis), b = second.regionCount(along: axis)
        return .split(
            id,
            axis,
            pinned.contains(id) ? ratio : Double(a) / Double(a + b),
            first.balanced(keeping: pinned),
            second.balanced(keeping: pinned)
        )
    }
}

struct WorkspaceTab: Identifiable {
    let id: UUID
    var label: String?
    var clearPlaceholder: TabClearPlaceholder? = nil
    var layout: PaneLayout
    var focused: UUID {
        didSet {
            guard focused != oldValue else { return }
            let live = Set(paneIDs)
            var seen = Set<UUID>()
            recentPaneFocus = ([focused, oldValue] + recentPaneFocus).filter { live.contains($0) && seen.insert($0).inserted }
            // A server-hosted tab: the app tells the server (`window.note_focus`), which puts the
            // pane first; this copy does the same until the next snapshot brings the server's.
            if let order = serverFocusOrder { serverFocusOrder = [focused] + order.filter { $0 != focused } }
        }
    }
    private(set) var recentPaneFocus: [UUID] = []
    /// A tab hosted by `fugue-server` (`focus_order.v1`): its panes in the order any client last
    /// focused them, the app, Web Shell pages and the CLI alike (the window's `recent_focus`). Its
    /// icons stack in this order, as the Web Shell's do, so both show the same stack whichever was
    /// clicked last. `nil` for a local tab, or a server without the feature: the app's own order.
    var serverFocusOrder: [UUID]?
    var floating: [FloatingPaneGroup] = []
    var dockAnchors: [UUID: PaneDockAnchor] = [:]
    var paneIDs: [UUID] { layout.panes + floating.flatMap { $0.layout.panes } }
    /// Panes drawn on screen: the tiled layer plus floating layers that are not minimized.
    var visiblePaneIDs: [UUID] { layout.panes + floating.filter { !$0.minimized }.flatMap { $0.layout.panes } }
    /// Floating layers hidden by the last minimize toggle, restored by the next one.
    var lastMinimizedFloating: [UUID] = []
    var iconPaneIDs: [UUID] { iconPaneIDs(limit: 3) }

    func iconPaneIDs(limit: Int) -> [UUID] {
        let live = Set(paneIDs)
        var seen = Set<UUID>()
        // The server's order first, then its focused pane, then the rest, as its `tab_icons` does.
        let order = serverFocusOrder.map { $0 + [focused] } ?? ([focused] + recentPaneFocus)
        return Array((order + paneIDs).filter { live.contains($0) && seen.insert($0).inserted }.prefix(min(5, max(0, limit))))
    }

    /// The server's focus order of this tab arrived (a snapshot), or one client's focus
    /// (`window.focus_noted`): `pane` goes first, as the server's `note_focus` puts it.
    mutating func noteServerFocus(_ pane: UUID) {
        guard let order = serverFocusOrder, order.first != pane else { return }
        serverFocusOrder = [pane] + order.filter { $0 != pane }
    }

    /// `id` is the server's window id for a tab hosted by `fugue-server`.
    init(id: UUID = UUID(), layout: PaneLayout, focused: UUID) {
        self.id = id
        self.layout = layout
        self.focused = focused
        self.recentPaneFocus = [focused]
    }

    func removingPane(_ pane: UUID, autobalance: Bool, keeping pinned: Set<UUID> = []) -> WorkspaceTab? {
        guard paneIDs.count > 1, paneIDs.contains(pane) else { return nil }
        let order = paneIDs
        var result = self
        if let group = result.floating.firstIndex(where: { $0.layout.panes.contains(pane) }) {
            if let remaining = result.floating[group].layout.removing(pane) {
                result.floating[group].layout = autobalance ? remaining.balanced(keeping: pinned) : remaining
            } else { result.floating.remove(at: group) }
        } else if let remaining = result.layout.removing(pane) {
            result.layout = autobalance ? remaining.balanced(keeping: pinned) : remaining
        } else if let promoted = result.floating.first(where: { !$0.minimized }) ?? result.floating.first {
            result.layout = promoted.layout
            result.floating.removeAll { $0.id == promoted.id }
            for id in promoted.layout.panes { result.dockAnchors.removeValue(forKey: id) }
        } else { return nil }
        result.dockAnchors.removeValue(forKey: pane)
        if !result.paneIDs.contains(result.focused) {
            let visible = result.visiblePaneIDs
            result.focused = visible[min(order.firstIndex(of: pane) ?? 0, visible.count - 1)]
        }
        return result
    }
}

struct PaneTabTransferContext {
    let tab: UUID
    let pane: UUID
}

struct PaneTabDestination: Identifiable {
    let id: UUID
    let title: String
}

/// Owns a workspace session's pane-split-tree, tabs, selection, zoom, mute, floating-pane,
/// divider-pinning, and naming domain state & mutations independently of AppKit window chrome.
final class WorkspaceSession: ObservableObject {
    struct Callbacks {
        var onTabsDidChange: () -> Void = {}
        var onSelectedTabDidChange: (_ oldValue: UUID?, _ newValue: UUID?) -> Void = { _, _ in }
        var onZoomedDidChange: (_ oldValue: UUID?, _ newValue: UUID?) -> Void = { _, _ in }
        var onPanesDidChange: () -> Void = {}
        var onNotificationStateChanged: () -> Void = {}
    }

    struct DetachedTabTransfer {
        let tab: WorkspaceTab
        let panes: [TerminalPane]
        let resizedDividers: Set<UUID>
        let wasMuted: Bool
        let movedZoom: UUID?
        let wasSelected: Bool
        let sourceIndex: Int
        let leftSessionEmpty: Bool
    }

    enum ClosePaneOutcome {
        case ignored
        case updated(isCurrent: Bool, focusPane: TerminalPane?, restoreFocus: Bool)
        case closeTab(UUID)
    }

    enum CloseTabOutcome {
        case ignored
        case sessionEmpty
        case updated(selectTabID: UUID?)
    }

    let controlID: UUID
    let initialDirectory: String
    let defaultWorkspaceName: String
    var callbacks = Callbacks()
    var clearTabNameTemplateProvider: () -> String = { SessionClearTabNamingPreference.defaultTemplate }

    @Published var workspaceName: String
    @Published var tabs: [WorkspaceTab] = [] {
        didSet { callbacks.onTabsDidChange() }
    }
    @Published var selectedTab: UUID? {
        didSet {
            if selectedTab != oldValue {
                callbacks.onSelectedTabDidChange(oldValue, selectedTab)
            }
        }
    }
    @Published var zoomed: UUID? {
        didSet {
            if zoomed != oldValue {
                callbacks.onZoomedDidChange(oldValue, zoomed)
            }
        }
    }
    @Published var mutedTabs: Set<UUID> = []
    /// Optional default Feishu group inherited by new tabs opened in this session.
    @Published var feishuDefaultRoute: FeishuGroupDefaultRoute? = nil
    var panes: [UUID: TerminalPane] = [:] {
        didSet { callbacks.onPanesDidChange() }
    }
    /// Dividers the user dragged or resized; autobalance leaves them where they are.
    var resizedDividers: Set<UUID> = []
    private(set) var isClosed = false

    init(
        controlID: UUID = UUID(),
        initialDirectory: String,
        defaultWorkspaceName: String
    ) {
        self.controlID = controlID
        self.initialDirectory = initialDirectory
        self.defaultWorkspaceName = defaultWorkspaceName
        self.workspaceName = defaultWorkspaceName
    }

    // MARK: - Queries

    var currentTab: WorkspaceTab? {
        isClosed ? nil : tabs.first { $0.id == selectedTab }
    }

    var focusedPane: TerminalPane? {
        currentTab.flatMap { panes[$0.focused] }
    }

    var hasFloatingLayers: Bool {
        currentTab.map { !$0.floating.isEmpty } ?? false
    }

    var minimizedFloatingGroups: [FloatingPaneGroup] {
        currentTab?.floating.filter(\.minimized) ?? []
    }

    func floatingGroup(for pane: UUID) -> FloatingPaneGroup? {
        currentTab?.floating.first { $0.layout.panes.contains(pane) }
    }

    func presentsPane(_ pane: TerminalPane) -> Bool {
        guard !isClosed, !pane.isClosed, panes[pane.id] === pane, let tab = currentTab,
              tab.paneIDs.contains(pane.id) else { return false }
        return zoomed == nil || zoomed == pane.id
    }

    // MARK: - Tab Muting & Statuses

    func isTabMuted(_ id: UUID) -> Bool {
        mutedTabs.contains(id)
    }

    func setTabMuted(_ id: UUID, muted: Bool) {
        guard !isClosed, tabs.contains(where: { $0.id == id }) else { return }
        guard muted ? mutedTabs.insert(id).inserted : mutedTabs.remove(id) != nil else { return }
        callbacks.onNotificationStateChanged()
    }

    func toggleTabMuted(_ id: UUID) {
        setTabMuted(id, muted: !isTabMuted(id))
    }

    func paneIsMuted(_ paneID: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.paneIDs.contains(paneID) }) else { return false }
        return isTabMuted(tab.id)
    }

    func markStatusesSeen(in tab: UUID?, reportingToServer: Bool = true) {
        guard let tab, let paneIDs = tabs.first(where: { $0.id == tab })?.paneIDs else { return }
        for id in paneIDs { panes[id]?.markStatusesSeen(reportingToServer: reportingToServer) }
    }

    static let activityPriorityGroups: [(state: ProgramActivityState, title: String)] = [
        (.blocked, "Blocked"),
        (.error, "Failed"),
        (.working, "Working"),
        (.done, "Done")
    ]

    /// The live panes of `tab` in layout order.
    func livePanes(_ tab: WorkspaceTab) -> [TerminalPane] {
        tab.paneIDs.compactMap { panes[$0] }.filter { !$0.isClosed }
    }

    /// Whether the tab's state comes from fugue-server's activity (`activity.v1`): its panes run on
    /// a server that resolves it. Otherwise the legacy fold of the raw records applies.
    func tabUsesServerActivity(_ tab: WorkspaceTab) -> Bool {
        livePanes(tab).contains(where: \.usesServerActivity)
    }

    /// The tab's rollup over its panes' server activity (D2), keeping only the states the user
    /// includes in Activity.
    func tabActivityRollup(_ tab: WorkspaceTab, notifications: NotificationPreferences) -> ServerActivityRollup.Result? {
        ServerActivityRollup.best(livePanes(tab)) { notifications.includesInActivity($0) }
    }

    /// The pane whose state a tab row shows: with server activity, the rollup's best block (D2),
    /// so a split's agent shows even while its shell has focus; nil for the legacy focused pane.
    func tabStatusPane(_ tab: WorkspaceTab, notifications: NotificationPreferences) -> TerminalPane? {
        guard tabUsesServerActivity(tab) else { return nil }
        return ServerActivityRollup.best(livePanes(tab)) { notifications.enables($0) }?.pane
    }

    /// The pane whose unseen dot a tab row shows: any unread block of the tab, best first.
    func tabUnseenPane(_ tab: WorkspaceTab) -> TerminalPane? {
        guard tabUsesServerActivity(tab) else { return nil }
        return livePanes(tab).filter { $0.unseenStatus != nil }
            .min { ($0.serverActivity?.groupRank ?? 9) < ($1.serverActivity?.groupRank ?? 9) }
    }

    func sidebarActivityState(_ tab: WorkspaceTab, notifications: NotificationPreferences) -> (state: ProgramActivityState, since: Date)? {
        if tabUsesServerActivity(tab) {
            guard let best = tabActivityRollup(tab, notifications: notifications),
                  let state = ProgramActivityState(status: best.activity.state) else { return nil }
            return (state, best.activity.since)
        }
        let statuses = tab.paneIDs.compactMap { panes[$0] }.filter { !$0.isClosed }
            .flatMap { $0.statuses.values.filter { notifications.includesInActivity($0.state) } }
        for group in Self.activityPriorityGroups {
            let matches = statuses.filter { ProgramActivityState(status: $0.state) == group.state }
            if let latest = matches.max(by: { $0.since < $1.since }) { return (group.state, latest.since) }
        }
        return nil
    }

    func sidebarActivityRank(_ tab: WorkspaceTab) -> Int {
        if tabUsesServerActivity(tab) {
            // D3: one order everywhere, blocked > error > working > done.
            return ServerActivityRollup.best(livePanes(tab))?.activity.groupRank ?? 4
        }
        let states = tab.paneIDs.compactMap { panes[$0] }.flatMap {
            $0.statuses.values.compactMap { ProgramActivityState(status: Int($0.state)) }
        }
        let order: [ProgramActivityState] = [.blocked, .error, .done, .working]
        return states.compactMap { order.firstIndex(of: $0) }.min() ?? order.count
    }

    func sidebarTabHasActivity(_ tab: WorkspaceTab, notifications: NotificationPreferences) -> Bool {
        guard !isTabMuted(tab.id) else { return false }
        return tab.paneIDs.contains { paneID in
            guard let pane = panes[paneID], !pane.isClosed else { return false }
            return pane.activityRecords.values.contains { notifications.includesInActivity($0.state) }
        }
    }

    func sidebarTabMatchesFilter(
        _ tab: WorkspaceTab,
        query: String,
        activityOnly: Bool,
        notifications: NotificationPreferences,
        hostName: String? = nil
    ) -> Bool {
        if activityOnly, !sidebarTabHasActivity(tab, notifications: notifications) { return false }
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return true }
        var candidates: [String] = [workspaceName]
        if let hostName, !hostName.isEmpty { candidates.append(hostName) }
        if let label = tab.label, !label.isEmpty { candidates.append(label) }
        for paneID in tab.paneIDs {
            guard let pane = panes[paneID] else { continue }
            candidates.append(contentsOf: [pane.title, pane.reportedTitle, pane.programName, pane.cwd, pane.displayPath])
        }
        return tokens.allSatisfy { token in candidates.contains { $0.localizedCaseInsensitiveContains(token) } }
    }

    func activityDockBadgeCount(notifications: NotificationPreferences) -> Int {
        guard !isClosed else { return 0 }
        let live = panes.values.filter { !$0.isClosed && !paneIsMuted($0.id) }
        // Server activity: one per unread block (an attention no client has shown yet).
        let unreadBlocks = live.filter { pane in
            guard let activity = pane.serverActivity else { return false }
            return pane.activityUnread && notifications.badges(activity.state)
        }.count
        return unreadBlocks + live.filter { !$0.usesServerActivity }
            .flatMap { $0.statuses.values }
            .filter { notifications.badges($0.state) }
            .count
    }

    func applySessionPreferences(_ preferences: TerminalSessionPreferences) {
        for pane in panes.values {
            pane.preferGeneratedTitles = preferences.preferGeneratedTitles
            pane.setScrollbackMaxBytes(preferences.scrollbackMaxBytes)
        }
    }

    // MARK: - Naming

    @discardableResult
    func setWorkspaceName(_ value: String) throws -> String {
        guard !isClosed else { throw LocalControlFailure("The workspace is closed") }
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.unicodeScalars.count <= 128 else { throw LocalControlFailure("Label must be at most 128 characters") }
        guard !label.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw LocalControlFailure("Label contains a control character")
        }
        workspaceName = label.isEmpty ? defaultWorkspaceName : label
        refreshClearPlaceholdersForWorkspaceName()
        return workspaceName
    }

    @discardableResult
    func setTabLabel(_ id: UUID, label value: String) throws -> String? {
        guard !isClosed else { throw LocalControlFailure("The workspace is closed") }
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            throw LocalControlFailure("Window not found")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.count <= 128 else {
            throw LocalControlFailure("Label must be at most 128 characters")
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw LocalControlFailure("Label contains a control character")
        }
        let next = trimmed.isEmpty ? nil : trimmed
        tabs[index].label = next
        tabs[index].clearPlaceholder = nil
        return next
    }

    /// Applies the temporary session-clear tab label (rendered from the configured template,
    /// defaulting to `new · {{group}} · {{agent}}`) when a coding agent clears its conversation
    /// inside `paneID`. Preserves the pre-clear tab label and baseline pane title if already
    /// applied for this pane so duplicate signals stay idempotent.
    @discardableResult
    func applySessionClearTabPlaceholder(
        forPaneID paneID: UUID,
        detectedAgent: CodingAgent? = nil,
        now: Date = Date()
    ) -> String? {
        guard !isClosed,
              let index = tabs.firstIndex(where: { $0.paneIDs.contains(paneID) }),
              let pane = panes[paneID],
              !pane.isClosed else {
            return nil
        }
        let template = clearTabNameTemplateProvider()
        let statusAgent: CodingAgent? = pane.statuses.values.compactMap { status in
            CodingAgent.parse(status.app) ?? CodingAgent.detect(text: status.app)
        }.first
        let effectiveAgent = detectedAgent
            ?? CodingAgent.detect(programName: pane.programName)
            ?? statusAgent
            ?? CodingAgent.detect(text: pane.title)
            ?? pane.restoredAgentKind.flatMap(CodingAgent.init(rawValue:))
        if var existing = tabs[index].clearPlaceholder,
           existing.paneID == paneID,
           tabs[index].label == existing.label {
            let mergedAgent = effectiveAgent ?? existing.agent
            let updatedPlaceholder = SessionClearTabNaming.placeholderLabel(
                workspaceName: workspaceName,
                agent: mergedAgent,
                cwd: pane.cwd,
                template: template
            )
            if existing.label != updatedPlaceholder {
                existing.label = updatedPlaceholder
                tabs[index].label = updatedPlaceholder
            }
            if existing.agent != mergedAgent {
                existing.agent = mergedAgent
            }
            tabs[index].clearPlaceholder = existing
            return updatedPlaceholder
        }
        let placeholder = SessionClearTabNaming.placeholderLabel(
            workspaceName: workspaceName,
            agent: effectiveAgent,
            cwd: pane.cwd,
            template: template
        )
        let previousLabel: String? = {
            guard let current = tabs[index].label,
                  !SessionClearTabNaming.isPlaceholderLabel(current, template: template) else {
                return nil
            }
            return current
        }()
        let baselineTitle = SessionClearTabNaming.normalizedComparableTitle(
            pane.title,
            agent: effectiveAgent,
            cwd: pane.cwd
        )
        let baselineIsGeneric = SessionClearTabNaming.isResetOrGenericTitle(
            pane.title,
            agent: effectiveAgent,
            programName: pane.programName,
            cwd: pane.cwd
        )
        tabs[index].label = placeholder
        tabs[index].clearPlaceholder = TabClearPlaceholder(
            label: placeholder,
            paneID: paneID,
            baselinePaneTitle: baselineTitle,
            previousTabLabel: previousLabel,
            agent: effectiveAgent,
            sawResetTitle: baselineIsGeneric,
            appliedAt: now
        )
        return placeholder
    }

    /// Yields a tab's temporary session-clear placeholder back to dynamic pane titles
    /// once the cleared pane emits a genuine non-generic title for the new conversation.
    func handlePaneTitleChanged(paneID: UUID, newTitle: String, programName: String, cwd: String = "") {
        guard !isClosed,
              let index = tabs.firstIndex(where: { $0.clearPlaceholder?.paneID == paneID }),
              var placeholder = tabs[index].clearPlaceholder else {
            return
        }
        guard tabs[index].label == placeholder.label else {
            tabs[index].clearPlaceholder = nil
            return
        }
        let evaluation = SessionClearTabNaming.shouldYieldPlaceholder(
            placeholder,
            toPaneTitle: newTitle,
            programName: programName,
            cwd: cwd,
            template: clearTabNameTemplateProvider()
        )
        if evaluation.yield {
            tabs[index].label = nil
            tabs[index].clearPlaceholder = nil
        } else if evaluation.sawResetTitle && !placeholder.sawResetTitle {
            placeholder.sawResetTitle = true
            tabs[index].clearPlaceholder = placeholder
        }
    }

    func refreshClearPlaceholders() {
        let template = clearTabNameTemplateProvider()
        for index in tabs.indices {
            guard var placeholder = tabs[index].clearPlaceholder else { continue }
            guard tabs[index].label == placeholder.label else {
                tabs[index].clearPlaceholder = nil
                continue
            }
            let cwd = panes[placeholder.paneID]?.cwd ?? ""
            let updated = SessionClearTabNaming.placeholderLabel(
                workspaceName: workspaceName,
                agent: placeholder.agent,
                cwd: cwd,
                template: template
            )
            if placeholder.label != updated {
                placeholder.label = updated
                tabs[index].label = updated
                tabs[index].clearPlaceholder = placeholder
            }
        }
    }

    private func refreshClearPlaceholdersForWorkspaceName() {
        refreshClearPlaceholders()
    }

    // MARK: - Tab & Pane Registration / Selection / Ordering

    func registerPane(_ pane: TerminalPane) {
        panes[pane.id] = pane
    }

    @discardableResult
    func appendTab(pane: TerminalPane, label: String? = nil, focus shouldFocus: Bool = true, id: UUID = UUID()) -> Bool {
        var tab = WorkspaceTab(id: id, layout: .terminal(pane.id), focused: pane.id)
        if let label {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { tab.label = trimmed }
        }
        let hadSelected = selectedTab != nil && !tabs.isEmpty
        tabs.append(tab)
        if shouldFocus || !hadSelected {
            selectedTab = tab.id
            zoomed = nil
            return true
        }
        return false
    }

    @discardableResult
    func selectTab(_ id: UUID) -> TerminalPane? {
        guard !isClosed, tabs.contains(where: { $0.id == id }) else { return nil }
        selectedTab = id
        zoomed = nil
        return focusedPane
    }

    @discardableResult
    func selectTab(index: Int) -> TerminalPane? {
        let resolved = index == -1 ? tabs.count - 1 : index
        guard tabs.indices.contains(resolved) else { return nil }
        return selectTab(tabs[resolved].id)
    }

    @discardableResult
    func nextTab(_ direction: Int = 1) -> TerminalPane? {
        guard let current = tabs.firstIndex(where: { $0.id == selectedTab }), !tabs.isEmpty else { return nil }
        return selectTab(tabs[(current + direction + tabs.count) % tabs.count].id)
    }

    func canMoveTab(_ direction: Int, tab id: UUID? = nil) -> Bool {
        guard !isClosed, direction == -1 || direction == 1,
              let index = tabs.firstIndex(where: { $0.id == (id ?? selectedTab) }) else { return false }
        return tabs.indices.contains(index + direction)
    }

    @discardableResult
    func focus(_ id: UUID) -> TerminalPane? {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.paneIDs.contains(id) }), let pane = panes[id] else {
            return nil
        }
        if selectedTab != tabs[index].id {
            selectedTab = tabs[index].id
            zoomed = nil
        }
        if let zoomed, zoomed != id { self.zoomed = nil }
        if let group = tabs[index].floating.firstIndex(where: { $0.minimized && $0.layout.panes.contains(id) }) {
            tabs[index].floating[group].minimized = false
        }
        if tabs[index].focused != id { tabs[index].focused = id }
        return pane
    }

    @discardableResult
    func nextPane(_ direction: Int = 1) -> TerminalPane? {
        guard let tab = currentTab, let index = tab.visiblePaneIDs.firstIndex(of: tab.focused) else { return nil }
        let count = tab.visiblePaneIDs.count
        return focus(tab.visiblePaneIDs[((index + direction) % count + count) % count])
    }

    // MARK: - Split Tree Mutations

    @discardableResult
    func insertSplitPane(
        direction: PaneDirection,
        anchor: UUID,
        added: TerminalPane,
        tabIndex: Int,
        divider: UUID = UUID(),
        ratio: Double = 0.5,
        rebalance: Bool,
        focus shouldFocus: Bool = true
    ) -> Bool {
        let clampedRatio = min(PaneGeometry.preferredRatios.upperBound, max(PaneGeometry.preferredRatios.lowerBound, ratio))
        let splitRatio = direction.insertsBefore ? clampedRatio : (1.0 - clampedRatio)
        let first = PaneLayout.terminal(direction.insertsBefore ? added.id : anchor)
        let second = PaneLayout.terminal(direction.insertsBefore ? anchor : added.id)
        if let group = tabs[tabIndex].floating.firstIndex(where: { $0.layout.panes.contains(anchor) }) {
            let layout = tabs[tabIndex].floating[group].layout.replacing(anchor, with: .split(divider, direction.axis, splitRatio, first, second))
            tabs[tabIndex].floating[group].layout = rebalance ? layout.balanced(keeping: resizedDividers) : layout
        } else {
            let layout = tabs[tabIndex].layout.replacing(anchor, with: .split(divider, direction.axis, splitRatio, first, second))
            tabs[tabIndex].layout = rebalance ? layout.balanced(keeping: resizedDividers) : layout
        }
        if shouldFocus {
            selectedTab = tabs[tabIndex].id
            tabs[tabIndex].focused = added.id
            zoomed = nil
            return true
        }
        return false
    }

    func insertSplitPaneInAnyTab(
        direction: PaneDirection,
        anchor: UUID,
        added: TerminalPane,
        tabIndex: Int,
        ratio: Double = 0.5,
        rebalance: Bool
    ) {
        let clampedRatio = min(PaneGeometry.preferredRatios.upperBound, max(PaneGeometry.preferredRatios.lowerBound, ratio))
        let splitRatio = direction.insertsBefore ? clampedRatio : (1.0 - clampedRatio)
        let first = PaneLayout.terminal(direction.insertsBefore ? added.id : anchor)
        let second = PaneLayout.terminal(direction.insertsBefore ? anchor : added.id)
        let divider = UUID()
        if let group = tabs[tabIndex].floating.firstIndex(where: { $0.layout.panes.contains(anchor) }) {
            let layout = tabs[tabIndex].floating[group].layout.replacing(anchor, with: .split(divider, direction.axis, splitRatio, first, second))
            tabs[tabIndex].floating[group].layout = rebalance ? layout.balanced(keeping: resizedDividers) : layout
        } else {
            let layout = tabs[tabIndex].layout.replacing(anchor, with: .split(divider, direction.axis, splitRatio, first, second))
            tabs[tabIndex].layout = rebalance ? layout.balanced(keeping: resizedDividers) : layout
        }
        tabs[tabIndex].focused = added.id
        if selectedTab == tabs[tabIndex].id, zoomed != nil {
            zoomed = nil
        }
    }

    @discardableResult
    func resizeDividerInAnyTab(_ dividerID: UUID, ratio: Double) -> Bool {
        guard !isClosed, ratio.isFinite else { return false }
        let clamped = min(PaneGeometry.preferredRatios.upperBound, max(PaneGeometry.preferredRatios.lowerBound, ratio))
        for index in tabs.indices {
            let inTiled = tabs[index].layout.dividerIDs.contains(dividerID)
            let inFloating = tabs[index].floating.contains { $0.layout.dividerIDs.contains(dividerID) }
            guard inTiled || inFloating else { continue }
            resizedDividers.insert(dividerID)
            if inTiled {
                tabs[index].layout = tabs[index].layout.resizing(dividerID, ratio: clamped)
            }
            for group in tabs[index].floating.indices {
                tabs[index].floating[group].layout = tabs[index].floating[group].layout.resizing(dividerID, ratio: clamped)
            }
            return true
        }
        return false
    }

    func keyboardResizeTarget(_ direction: PaneDirection, for targetPane: UUID? = nil, blocked: Bool = false) -> (UUID, Double)? {
        guard !isClosed, !blocked, zoomed == nil else { return nil }
        let targetID = targetPane ?? currentTab?.focused
        guard let targetID,
              let tab = tabs.first(where: { $0.paneIDs.contains(targetID) }) else { return nil }
        func closest(_ layout: PaneLayout) -> (UUID, Double)? {
            guard layout.panes.contains(targetID) else { return nil }
            guard case .split(let id, let axis, let ratio, let first, let second) = layout else { return nil }
            return closest(first) ?? closest(second) ?? (axis == direction.axis ? (id, ratio) : nil)
        }
        return closest(tab.layout) ?? tab.floating.compactMap { closest($0.layout) }.first
    }

    @discardableResult
    func resizePane(_ paneID: UUID? = nil, direction: PaneDirection, amount: Double = 5, blocked: Bool = false) -> Bool {
        guard amount.isFinite, amount > 0,
              let targetID = paneID ?? currentTab?.focused,
              let tabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(targetID) }),
              let (dividerID, ratio) = keyboardResizeTarget(direction, for: targetID, blocked: blocked) else { return false }
        let desired = min(
            PaneGeometry.preferredRatios.upperBound,
            max(PaneGeometry.preferredRatios.lowerBound, ratio + (direction == .left || direction == .up ? -1 : 1) * amount / 100)
        )
        guard desired != ratio else { return true }
        resizedDividers.insert(dividerID)
        tabs[tabIndex].layout = tabs[tabIndex].layout.resizing(dividerID, ratio: desired)
        for group in tabs[tabIndex].floating.indices {
            tabs[tabIndex].floating[group].layout = tabs[tabIndex].floating[group].layout.resizing(dividerID, ratio: desired)
        }
        return true
    }

    func resizeDivider(_ id: UUID, ratio: Double) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return }
        resizedDividers.insert(id)
        tabs[index].layout = tabs[index].layout.resizing(id, ratio: ratio)
        for group in tabs[index].floating.indices {
            tabs[index].floating[group].layout = tabs[index].floating[group].layout.resizing(id, ratio: ratio)
        }
    }

    func balanceSplits() {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return }
        let layout = tabs[index].layout.balanced()
        if layout != tabs[index].layout { tabs[index].layout = layout }
        for group in tabs[index].floating.indices {
            tabs[index].floating[group].layout = tabs[index].floating[group].layout.balanced()
        }
        resizedDividers.subtract(tabs[index].layout.dividerIDs)
        for group in tabs[index].floating.indices { resizedDividers.subtract(tabs[index].floating[group].layout.dividerIDs) }
    }

    @discardableResult
    func moveDivider(
        _ id: UUID,
        movement: CGFloat,
        available: CGFloat,
        limits: ClosedRange<Double> = PaneGeometry.preferredRatios
    ) -> CGFloat {
        guard available > 0, available.isFinite, movement.isFinite,
              let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return 0 }
        let group = tabs[index].floating.firstIndex { $0.layout.dividerRatio(id) != nil }
        let current = group.map { tabs[index].floating[$0].layout } ?? tabs[index].layout
        guard let stored = current.dividerRatio(id) else { return 0 }
        let before = min(limits.upperBound, max(limits.lowerBound, stored))
        let layout = current.resizing(id, ratio: before + Double(movement / available), limits: limits)
        guard let after = layout.dividerRatio(id), after != before else { return 0 }
        resizedDividers.insert(id)
        if let group { tabs[index].floating[group].layout = layout }
        else { tabs[index].layout = layout }
        return CGFloat(after - before) * available
    }

    // MARK: - Zoom, Swap, Move & Tab Transfers

    func canZoom(_ pane: UUID? = nil) -> Bool {
        guard !isClosed, let tab = currentTab, let target = pane ?? focusedPane?.id,
              tab.paneIDs.contains(target), panes[target] != nil else { return false }
        return tab.paneIDs.count > 1 || zoomed == target
    }

    @discardableResult
    func toggleZoom(_ pane: UUID? = nil) -> TerminalPane? {
        guard canZoom(pane), let target = pane ?? focusedPane?.id else { return nil }
        zoomed = zoomed == target ? nil : target
        return focus(target)
    }

    func setZoom(pane: UUID? = nil, enabled: Bool? = nil) throws -> (zoomed: Bool, paneToFocus: TerminalPane?) {
        guard !isClosed else { throw LocalControlFailure("The workspace is closed") }
        let target = pane ?? focusedPane?.id
        guard let target, let tab = tabs.first(where: { $0.paneIDs.contains(target) }),
              panes[target] != nil else {
            throw LocalControlFailure("Block is not in this workspace")
        }
        if selectedTab != tab.id {
            selectedTab = tab.id
            zoomed = nil
        }
        let nextZoomed: Bool
        switch enabled {
        case .some(true): nextZoomed = true
        case .some(false): nextZoomed = false
        case .none: nextZoomed = (zoomed != target)
        }
        if nextZoomed {
            guard tab.paneIDs.count > 1 || zoomed == target else {
                throw LocalControlFailure("Cannot zoom the only block in a window")
            }
            zoomed = target
            return (true, focus(target))
        } else {
            if zoomed == target || pane == nil { zoomed = nil }
            return (false, focusedPane)
        }
    }

    func swapFocusedPane(with target: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return }
        let source = tabs[index].focused
        if let group = tabs[index].floating.firstIndex(where: { $0.layout.panes.contains(source) }) {
            tabs[index].floating[group].layout = tabs[index].floating[group].layout.swapping(source, target)
        } else {
            tabs[index].layout = tabs[index].layout.swapping(source, target)
        }
    }

    func swapPanes(_ firstID: UUID, _ secondID: UUID) throws {
        guard !isClosed else { throw LocalControlFailure("The workspace is closed") }
        guard firstID != secondID else { return }
        guard let firstTabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(firstID) }),
              let secondTabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(secondID) }),
              panes[firstID] != nil, panes[secondID] != nil else {
            throw LocalControlFailure("Both blocks must exist in non-detached tabs of the same workspace")
        }
        zoomed = nil
        if firstTabIndex == secondTabIndex {
            tabs[firstTabIndex].layout = tabs[firstTabIndex].layout.swapping(firstID, secondID)
            for idx in tabs[firstTabIndex].floating.indices {
                tabs[firstTabIndex].floating[idx].layout = tabs[firstTabIndex].floating[idx].layout.swapping(firstID, secondID)
            }
        } else {
            var updated = tabs
            func replace(_ id: UUID, with replacement: UUID, in tab: inout WorkspaceTab) {
                tab.layout = tab.layout.replacing(id, with: .terminal(replacement))
                for idx in tab.floating.indices {
                    tab.floating[idx].layout = tab.floating[idx].layout.replacing(id, with: .terminal(replacement))
                }
                if tab.focused == id { tab.focused = replacement }
            }
            replace(firstID, with: secondID, in: &updated[firstTabIndex])
            replace(secondID, with: firstID, in: &updated[secondTabIndex])
            tabs = updated
        }
    }

    func movePaneBeside(
        source: UUID,
        target: UUID,
        direction: PaneDirection,
        ratio: Double = 0.5,
        autobalanceSplits: Bool,
        focus shouldFocus: Bool = true
    ) throws -> (movedPane: TerminalPane, shouldFocusMoved: Bool) {
        guard !isClosed else { throw LocalControlFailure("The workspace is closed") }
        guard source != target else { throw LocalControlFailure("Cannot move a block onto itself") }
        guard let sourceTabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(source) }),
              let targetTabIndex = tabs.firstIndex(where: { $0.paneIDs.contains(target) }),
              let movedPane = panes[source], panes[target] != nil else {
            throw LocalControlFailure("Source and target blocks must exist in non-detached tabs of the same workspace")
        }
        let clamped = min(PaneGeometry.preferredRatios.upperBound, max(PaneGeometry.preferredRatios.lowerBound, ratio))
        let splitRatio = direction.insertsBefore ? clamped : (1.0 - clamped)
        let first = PaneLayout.terminal(direction.insertsBefore ? source : target)
        let second = PaneLayout.terminal(direction.insertsBefore ? target : source)
        let insertion = PaneLayout.split(UUID(), direction.axis, splitRatio, first, second)

        zoomed = nil
        if sourceTabIndex == targetTabIndex {
            var tab = tabs[sourceTabIndex]
            guard let stripped = tab.removingPane(source, autobalance: false) else {
                throw LocalControlFailure("Cannot remove source block from its current layout")
            }
            tab = stripped
            if let group = tab.floating.firstIndex(where: { $0.layout.panes.contains(target) }) {
                tab.floating[group].layout = tab.floating[group].layout.replacing(target, with: insertion)
            } else {
                tab.layout = tab.layout.replacing(target, with: insertion)
            }
            if shouldFocus { tab.focused = source }
            tabs[sourceTabIndex] = tab
            if shouldFocus {
                selectedTab = tab.id
                return (movedPane, true)
            }
            return (movedPane, false)
        }

        let sourceTab = tabs[sourceTabIndex]
        let remainingSource = sourceTab.removingPane(source, autobalance: autobalanceSplits, keeping: resizedDividers)
        var destTab = tabs[targetTabIndex]
        if let group = destTab.floating.firstIndex(where: { $0.layout.panes.contains(target) }) {
            destTab.floating[group].layout = destTab.floating[group].layout.replacing(target, with: insertion)
        } else {
            destTab.layout = destTab.layout.replacing(target, with: insertion)
        }
        if shouldFocus { destTab.focused = source }

        var updated: [WorkspaceTab] = []
        for tab in tabs {
            if tab.id == sourceTab.id {
                if let remainingSource { updated.append(remainingSource) }
            } else if tab.id == destTab.id {
                updated.append(destTab)
            } else {
                updated.append(tab)
            }
        }
        tabs = updated
        if shouldFocus || (selectedTab == sourceTab.id && remainingSource == nil) {
            selectedTab = destTab.id
            return (movedPane, shouldFocus)
        }
        return (movedPane, false)
    }

    func movePaneToNewTab(target: UUID, autobalanceSplits: Bool) -> TerminalPane? {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              let remaining = tabs[index].removingPane(target, autobalance: autobalanceSplits, keeping: resizedDividers) else {
            return nil
        }
        var updated = tabs
        updated[index] = remaining
        updated.append(WorkspaceTab(layout: .terminal(target), focused: target))
        tabs = updated
        zoomed = nil
        return focusedPane
    }

    func movePaneToTab(target: UUID, destination: UUID, receiver: WorkspaceTab, autobalanceSplits: Bool) -> TerminalPane? {
        guard let moved = panes[target],
              let sourceIndex = tabs.firstIndex(where: { $0.id == selectedTab }) else { return nil }
        let source = tabs[sourceIndex]
        let remaining = source.removingPane(target, autobalance: autobalanceSplits, keeping: resizedDividers)
        var updated = tabs
        updated = updated.compactMap { tab in
            if tab.id == source.id { return remaining }
            return tab.id == destination ? receiver : tab
        }
        tabs = updated
        selectedTab = destination
        zoomed = nil
        return moved
    }

    func detachTabForMove(_ id: UUID) -> DetachedTabTransfer? {
        guard !isClosed,
              let source = tabs.firstIndex(where: { $0.id == id }),
              tabs[source].paneIDs.allSatisfy({ panes[$0] != nil }) else { return nil }
        let tab = tabs[source]
        let wasSelected = selectedTab == id
        let movedZoom = wasSelected ? zoomed : nil
        if wasSelected { zoomed = nil }
        var dividers = Set(tab.layout.dividerIDs)
        for group in tab.floating { dividers.formUnion(group.layout.dividerIDs) }
        let transferDividers = resizedDividers.intersection(dividers)
        let wasMuted = mutedTabs.remove(id) != nil
        var movedPanes: [TerminalPane] = []
        for paneID in tab.paneIDs {
            if let pane = panes.removeValue(forKey: paneID) {
                pane.view?.relinquishPresentation()
                movedPanes.append(pane)
            }
        }
        tabs.remove(at: source)
        pruneResizedDividers()
        return DetachedTabTransfer(
            tab: tab,
            panes: movedPanes,
            resizedDividers: transferDividers,
            wasMuted: wasMuted,
            movedZoom: movedZoom,
            wasSelected: wasSelected,
            sourceIndex: source,
            leftSessionEmpty: tabs.isEmpty
        )
    }

    func acceptMovedTab(_ transfer: DetachedTabTransfer, at index: Int?, bindPane: (TerminalPane) -> Void) -> TerminalPane? {
        resizedDividers.formUnion(transfer.resizedDividers)
        if transfer.wasMuted { mutedTabs.insert(transfer.tab.id) }
        for pane in transfer.panes {
            panes[pane.id] = pane
            bindPane(pane)
        }
        var movedTab = transfer.tab
        if var placeholder = movedTab.clearPlaceholder, movedTab.label == placeholder.label {
            let cwd = panes[placeholder.paneID]?.cwd ?? ""
            let updated = SessionClearTabNaming.placeholderLabel(
                workspaceName: workspaceName,
                agent: placeholder.agent,
                cwd: cwd,
                template: clearTabNameTemplateProvider()
            )
            placeholder.label = updated
            movedTab.label = updated
            movedTab.clearPlaceholder = placeholder
        }
        tabs.insert(movedTab, at: min(max(0, index ?? tabs.count), tabs.count))
        let focusTarget = selectTab(transfer.tab.id)
        zoomed = transfer.movedZoom.flatMap { transfer.tab.paneIDs.contains($0) ? $0 : nil }
        return focusTarget
    }

    // MARK: - Floating Pane Groups

    func canToggleFloating(_ pane: UUID? = nil) -> Bool {
        guard !isClosed, let tab = currentTab, let pane = pane ?? focusedPane?.id,
              tab.paneIDs.contains(pane) else { return false }
        return floatingGroup(for: pane) != nil || tab.layout.panes.count > 1
    }

    @discardableResult
    func toggleMinimizeFloating() -> TerminalPane? {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              !tabs[index].floating.isEmpty else { return nil }
        let tab = tabs[index]
        if let group = tab.floating.firstIndex(where: { !$0.minimized && $0.layout.panes.contains(tab.focused) }) ?? tab.floating.lastIndex(where: { !$0.minimized }) {
            return minimizeFloatingGroups([tab.floating[group].id], at: index)
        } else if let id = tab.lastMinimizedFloating.last(where: { id in tab.floating.contains { $0.id == id && $0.minimized } }) ?? tab.floating.last(where: \.minimized)?.id {
            return restoreFloatingGroup(id, focus: true)
        }
        return nil
    }

    @discardableResult
    func toggleMinimizeAllFloating() -> TerminalPane? {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              !tabs[index].floating.isEmpty else { return nil }
        let visible = tabs[index].floating.filter { !$0.minimized }.map(\.id)
        if !visible.isEmpty { return minimizeFloatingGroups(visible, at: index) }
        let remembered = tabs[index].lastMinimizedFloating.filter { id in tabs[index].floating.contains { $0.id == id } }
        let restoring = remembered.isEmpty ? tabs[index].floating.map(\.id) : remembered
        for group in tabs[index].floating.indices where restoring.contains(tabs[index].floating[group].id) {
            tabs[index].floating[group].minimized = false
        }
        tabs[index].lastMinimizedFloating = []
        objectWillChange.send()
        return nil
    }

    private func minimizeFloatingGroups(_ ids: [UUID], at index: Int) -> TerminalPane? {
        for group in tabs[index].floating.indices where ids.contains(tabs[index].floating[group].id) {
            tabs[index].floating[group].minimized = true
        }
        tabs[index].lastMinimizedFloating = ids
        let visible = Set(tabs[index].visiblePaneIDs)
        if !visible.contains(tabs[index].focused) {
            zoomed = nil
            let target = tabs[index].recentPaneFocus.first(where: visible.contains) ?? tabs[index].layout.panes[0]
            return focus(target)
        } else if let zoomed, !visible.contains(zoomed) {
            self.zoomed = nil
        }
        return nil
    }

    @discardableResult
    func restoreFloatingGroup(_ id: UUID, focus shouldFocus: Bool) -> TerminalPane? {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              let group = tabs[index].floating.firstIndex(where: { $0.id == id }) else { return nil }
        tabs[index].floating[group].minimized = false
        tabs[index].lastMinimizedFloating.removeAll { $0 == id }
        guard shouldFocus else { return nil }
        let groupPanes = Set(tabs[index].floating[group].layout.panes)
        return focus(tabs[index].recentPaneFocus.first(where: groupPanes.contains) ?? tabs[index].floating[group].layout.panes[0])
    }

    @discardableResult
    func adjustFloating(
        _ id: UUID,
        movement: NSSize,
        resizeEdge: FloatingResizeEdge?,
        bounds: NSRect,
        backingScale: CGFloat,
        minimumForLayout: (PaneLayout) -> NSSize,
        frameForGroup: (FloatingPaneGroup) -> NSRect
    ) -> NSSize {
        guard !isClosed, movement.width.isFinite, movement.height.isFinite,
              let index = tabs.firstIndex(where: { $0.id == selectedTab }),
              let group = tabs[index].floating.firstIndex(where: { $0.id == id }) else { return .zero }
        let before = frameForGroup(tabs[index].floating[group])
        let minimum = minimumForLayout(tabs[index].floating[group].layout)
        var frame = FloatingGeometry.clamped(FloatingGeometry.resolved(tabs[index].floating[group].unitFrame, in: bounds), in: bounds, minimum: minimum)
        let movement = NSSize(
            width: (movement.width * backingScale).rounded() / backingScale,
            height: (movement.height * backingScale).rounded() / backingScale
        )
        if let resizeEdge {
            if resizeEdge.resizesLeading {
                let anchoredMaxX = frame.maxX
                let minX = min(max(bounds.minX, frame.minX + movement.width), anchoredMaxX - minimum.width)
                frame.origin.x = minX
                frame.size.width = max(minimum.width, anchoredMaxX - minX)
            } else if resizeEdge.resizesTrailing {
                let anchoredMinX = frame.minX
                let maxX = min(bounds.maxX, max(anchoredMinX + minimum.width, frame.maxX + movement.width))
                frame.size.width = max(minimum.width, maxX - anchoredMinX)
            }
            if resizeEdge.resizesTop {
                let anchoredMaxY = frame.maxY
                let minY = min(max(bounds.minY, frame.minY + movement.height), anchoredMaxY - minimum.height)
                frame.origin.y = minY
                frame.size.height = max(minimum.height, anchoredMaxY - minY)
            } else if resizeEdge.resizesBottom {
                let anchoredMinY = frame.minY
                let maxY = min(bounds.maxY, max(anchoredMinY + minimum.height, frame.maxY + movement.height))
                frame.size.height = max(minimum.height, maxY - anchoredMinY)
            }
        } else {
            frame.origin.x += movement.width
            frame.origin.y += movement.height
        }
        frame = FloatingGeometry.clamped(frame, in: bounds, minimum: minimum)
        let unit = FloatingGeometry.normalized(frame, in: bounds)
        if unit != tabs[index].floating[group].unitFrame { tabs[index].floating[group].unitFrame = unit }
        let after = frameForGroup(tabs[index].floating[group])
        guard let resizeEdge else {
            return NSSize(width: after.minX - before.minX, height: after.minY - before.minY)
        }
        let appliedWidth: CGFloat = resizeEdge.resizesLeading ? (after.minX - before.minX) :
            (resizeEdge.resizesTrailing ? (after.maxX - before.maxX) : 0)
        let appliedHeight: CGFloat = resizeEdge.resizesTop ? (after.minY - before.minY) :
            (resizeEdge.resizesBottom ? (after.maxY - before.maxY) : 0)
        return NSSize(width: appliedWidth, height: appliedHeight)
    }

    @discardableResult
    func toggleFloating(
        pane: UUID? = nil,
        autobalanceSplits: Bool,
        floatingBounds: () -> NSRect,
        minimumFloatingPaneSize: () -> NSSize,
        sourceRect: (UUID) -> NSRect?,
        bestFitDirection: (UUID) -> PaneDirection?
    ) -> TerminalPane? {
        guard canToggleFloating(pane), let target = pane ?? focusedPane?.id,
              let index = tabs.firstIndex(where: { $0.id == selectedTab }) else { return nil }
        if let group = tabs[index].floating.firstIndex(where: { $0.layout.panes.contains(target) }) {
            let current = tabs[index].floating[group].layout
            let anchor = tabs[index].dockAnchors.removeValue(forKey: target)
            if let anchor, let restored = tabs[index].layout.restoring(target, anchor: anchor) {
                tabs[index].layout = restored
            } else {
                let sibling = tabs[index].layout.panes[0]
                let direction = bestFitDirection(sibling) ?? .right
                let layout = tabs[index].layout.replacing(
                    sibling,
                    with: .split(UUID(), direction.axis, 0.5, .terminal(sibling), .terminal(target))
                )
                tabs[index].layout = autobalanceSplits ? layout.balanced(keeping: resizedDividers) : layout
            }
            if let layout = current.removing(target) { tabs[index].floating[group].layout = layout }
            else { tabs[index].floating.remove(at: group) }
        } else {
            guard let anchor = tabs[index].layout.dockAnchor(for: target),
                  let remaining = tabs[index].layout.removing(target),
                  let source = sourceRect(target) else { return nil }
            let bounds = floatingBounds()
            let frame = FloatingGeometry.initial(source: source, bounds: bounds, minimum: minimumFloatingPaneSize())
            tabs[index].dockAnchors[target] = anchor
            tabs[index].layout = remaining
            tabs[index].floating.append(FloatingPaneGroup(layout: .terminal(target), frame: frame, bounds: bounds))
        }
        zoomed = nil
        return focus(target)
    }

    // MARK: - Closing & Cleanup

    func closePaneInTab(
        _ tabID: UUID,
        pane id: UUID? = nil,
        autobalanceSplits: Bool,
        isGlass: Bool
    ) -> ClosePaneOutcome {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.id == tabID }) else { return .ignored }
        let isCurrent = selectedTab == tabID
        let target = id ?? (isCurrent ? focusedPane?.id : tabs[index].focused)
        guard let target, tabs[index].paneIDs.contains(target) else { return .ignored }
        let oldOrder = tabs[index].paneIDs
        let previousFocus = tabs[index].focused
        if let group = tabs[index].floating.firstIndex(where: { $0.layout.panes.contains(target) }) {
            let layout = tabs[index].floating[group].layout.removing(target)
            func removeFloatingPane() {
                panes.removeValue(forKey: target)?.close()
                tabs[index].dockAnchors.removeValue(forKey: target)
                if let layout {
                    tabs[index].floating[group].layout = autobalanceSplits ? layout.balanced(keeping: resizedDividers) : layout
                } else {
                    tabs[index].floating.remove(at: group)
                }
                if previousFocus == target {
                    let order = tabs[index].paneIDs
                    tabs[index].focused = order[min(oldOrder.firstIndex(of: target) ?? 0, order.count - 1)]
                }
                if isCurrent && zoomed == target { zoomed = nil }
                pruneResizedDividers()
            }
            if layout == nil && isGlass {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction, removeFloatingPane)
            } else {
                removeFloatingPane()
            }
            return .updated(isCurrent: isCurrent, focusPane: nil, restoreFocus: isCurrent)
        }
        if let layout = tabs[index].layout.removing(target) {
            panes.removeValue(forKey: target)?.close()
            tabs[index].layout = autobalanceSplits ? layout.balanced(keeping: resizedDividers) : layout
            if tabs[index].paneIDs.contains(previousFocus) { tabs[index].focused = previousFocus }
            else {
                let neighbor = min(oldOrder.firstIndex(of: target) ?? 0, layout.panes.count - 1)
                tabs[index].focused = layout.panes[neighbor]
            }
            if isCurrent && zoomed == target { zoomed = nil }
            pruneResizedDividers()
            return .updated(isCurrent: isCurrent, focusPane: isCurrent ? focusedPane : nil, restoreFocus: false)
        } else if let group = tabs[index].floating.first {
            panes.removeValue(forKey: target)?.close()
            tabs[index].layout = group.layout
            tabs[index].floating.removeFirst()
            for pane in group.layout.panes { tabs[index].dockAnchors.removeValue(forKey: pane) }
            if previousFocus == target { tabs[index].focused = group.layout.panes[0] }
            if isCurrent && zoomed == target { zoomed = nil }
            pruneResizedDividers()
            return .updated(isCurrent: isCurrent, focusPane: nil, restoreFocus: isCurrent)
        } else {
            return .closeTab(tabs[index].id)
        }
    }

    /// `detachPanes`: the panes run in `fugue-server`; let go of them without ending their programs.
    func closeTab(_ id: UUID, detachPanes: Bool = false) -> CloseTabOutcome {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return .ignored }
        mutedTabs.remove(id)
        for pane in tabs[index].paneIDs {
            if detachPanes { panes.removeValue(forKey: pane)?.detach() } else { panes.removeValue(forKey: pane)?.close() }
        }
        tabs.remove(at: index)
        pruneResizedDividers()
        if tabs.isEmpty { return .sessionEmpty }
        if selectedTab == id {
            return .updated(selectTabID: tabs[min(index, tabs.count - 1)].id)
        }
        return .updated(selectTabID: nil)
    }

    func pruneResizedDividers() {
        guard !resizedDividers.isEmpty else { return }
        var live = Set<UUID>()
        for tab in tabs {
            live.formUnion(tab.layout.dividerIDs)
            for group in tab.floating { live.formUnion(group.layout.dividerIDs) }
        }
        resizedDividers.formIntersection(live)
    }

    /// `detachPanes`: the panes run in `fugue-server`, which keeps their programs alive.
    func closeAll(detachPanes: Bool = false) {
        isClosed = true
        resizedDividers.removeAll()
        mutedTabs.removeAll()
        for pane in panes.values { if detachPanes { pane.detach() } else { pane.close() } }
        panes.removeAll()
        tabs.removeAll()
        selectedTab = nil
        zoomed = nil
    }
}
