import AppKit
import Combine
import FugueCodingAgents
import SwiftUI

// MARK: - Live Session / Tab Observer for Topic Routing UI

@MainActor
final class FeishuTopicRoutingSessionObserver: ObservableObject {
    @Published private(set) var revision: UInt64 = 0
    private var cancellables: [AnyCancellable] = []
    private var pollTimer: Timer?

    func bind(to coordinator: FeishuBridgeCoordinator, pollWhileActive: Bool) {
        resubscribe(models: coordinator.allWorkspaceModels)
        pollTimer?.invalidate()
        pollTimer = nil
        if pollWhileActive {
            let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self, weak coordinator] _ in
                Task { @MainActor [weak self, weak coordinator] in
                    guard let self, let coordinator else { return }
                    self.resubscribe(models: coordinator.allWorkspaceModels)
                    self.revision &+= 1
                }
            }
            timer.tolerance = 0.4
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        }
    }

    func resubscribe(models: [WorkspaceModel]) {
        cancellables.removeAll()
        for model in models {
            model.$tabs
                .dropFirst()
                .sink { [weak self] _ in self?.revision &+= 1 }
                .store(in: &cancellables)
            model.$workspaceName
                .dropFirst()
                .sink { [weak self] _ in self?.revision &+= 1 }
                .store(in: &cancellables)
            model.$feishuDefaultRoute
                .dropFirst()
                .sink { [weak self] _ in self?.revision &+= 1 }
                .store(in: &cancellables)
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        cancellables.removeAll()
    }

    deinit {
        pollTimer?.invalidate()
    }
}

// MARK: - Wrapping Flow Layout (macOS 13+, Xcode 16.1 SDK safe)

struct TopicRoutingWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            totalWidth = max(totalWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: min(totalWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}

// MARK: - Compact Topic Routing Card (Settings › Integrations › Feishu)

struct FeishuTopicRoutingSettingsCard: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.settingsInk) private var ink
    @ObservedObject var coordinator: FeishuBridgeCoordinator
    @StateObject private var sessionObserver = FeishuTopicRoutingSessionObserver()
    @State private var showSheet = false
    @State private var copiedCommand: String? = nil

    private var sessions: [WorkspaceModel] {
        _ = sessionObserver.revision
        _ = coordinator.topicRoutingRevision
        return coordinator.allWorkspaceModels
    }

    private var summary: (defaultGroups: Int, routedTabs: Int, flatTabs: Int, totalTabs: Int) {
        _ = sessionObserver.revision
        return coordinator.topicRoutingSummary()
    }

    private var configuredDefaultSessions: [(model: WorkspaceModel, route: FeishuGroupDefaultRoute)] {
        sessions.compactMap { model in
            guard let route = model.feishuDefaultRoute else { return nil }
            return (model, route)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Topic Routing"))
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(
                    L(
                        format: "%d session defaults · %d / %d tabs routed",
                        summary.defaultGroups,
                        summary.routedTabs,
                        summary.totalTabs
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("fugue-feishu-topic-routing-summary")
            }
            .padding(.horizontal, 10)

            VStack(alignment: .leading, spacing: 0) {
                if !coordinator.isTopicRoutingConfigured {
                    inlineCallout(
                        L("Connect a Feishu bot above to configure session default groups and tab topic routing."),
                        isWarning: false
                    )
                    .padding(10)

                    SettingsCardRule()

                    cliHintRow
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("Set default Feishu groups for new tabs per session, or route open tabs individually. Unset tabs use Direct Message."))
                                .font(.system(size: 12.5))
                                .fixedSize(horizontal: false, vertical: true)

                            if !configuredDefaultSessions.isEmpty {
                                TopicRoutingWrapLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                                    ForEach(configuredDefaultSessions, id: \.model.controlID) { item in
                                        HStack(spacing: 4) {
                                            Text(item.model.workspaceName)
                                                .fontWeight(.medium)
                                                .foregroundStyle(.primary)
                                            Text("→")
                                                .foregroundStyle(.tertiary)
                                            Text(item.route.displayName)
                                                .foregroundStyle(.secondary)
                                        }
                                        .font(.system(size: 11))
                                        .lineLimit(1)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6)
                                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                        )
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            showSheet = true
                        } label: {
                            HStack(spacing: 6) {
                                Text(L("Manage Topic Routing…"))
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text("\(summary.routedTabs)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 26)
                            .background(Color.accentColor, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("fugue-feishu-topic-routing-manage")
                    }
                    .padding(10)

                    if !coordinator.isTopicRoutingEditable {
                        inlineCallout(
                            L("Feishu bridge is paused. Enable Feishu above to edit routes; saved routes are shown read-only."),
                            isWarning: true
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                    } else if coordinator.routableTopicChats.isEmpty {
                        inlineCallout(
                            L("No available groups loaded. Existing routes can still be reset to Direct Message or refreshed."),
                            isWarning: true
                        )
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                    }

                    SettingsCardRule()

                    cliHintRow
                }
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("fugue-feishu-topic-routing-card")
        }
        .id("feishu-topic-routing")
        .onAppear {
            sessionObserver.bind(to: coordinator, pollWhileActive: true)
            if coordinator.isTopicRoutingEditable, coordinator.routableChatsNeverListed {
                Task { _ = await coordinator.refreshRoutableChats() }
            }
            #if DEBUG
            if coordinator.debugPendingOpenTopicRoutingSheet {
                coordinator.debugPendingOpenTopicRoutingSheet = false
                DispatchQueue.main.async { showSheet = true }
            }
            #endif
        }
        .onDisappear {
            sessionObserver.stop()
        }
        .onChange(of: coordinator.topicRoutingRevision) { _, _ in
            sessionObserver.resubscribe(models: coordinator.allWorkspaceModels)
        }
        #if DEBUG
        .onChange(of: coordinator.debugPendingOpenTopicRoutingSheet) { _, pending in
            if pending {
                coordinator.debugPendingOpenTopicRoutingSheet = false
                showSheet = true
            }
        }
        #endif
        .sheet(isPresented: $showSheet) {
            FeishuTopicRoutingSheet(
                coordinator: coordinator,
                onClose: { showSheet = false }
            )
            .environment(\.settingsInk, ink)
            .preferredColorScheme(colorScheme)
        }
    }

    @ViewBuilder
    private var cliHintRow: some View {
        TopicRoutingWrapLayout(horizontalSpacing: 6, verticalSpacing: 4) {
            Text(L("CLI:"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)

            cliChip("--feishu-chat oc_GROUP")
            cliChip("--no-feishu-route")
            cliChip("fugue feishu route")

            if let copiedCommand {
                Text(L(format: "Copied: %@", copiedCommand))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func cliChip(_ command: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            copiedCommand = command
            let captured = command
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if copiedCommand == captured { copiedCommand = nil }
            }
        } label: {
            Text(command)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(L("Copy command"))
    }

    private func inlineCallout(_ text: String, isWarning: Bool) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                (isWarning ? Color.orange.opacity(0.08) : Color.primary.opacity(0.03)),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isWarning ? Color.orange.opacity(0.28) : Color.primary.opacity(0.08),
                        lineWidth: 1
                    )
            )
    }
}

// MARK: - Topic Routing Management Sheet

struct FeishuTopicRoutingSheet: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsInk) private var ink
    @ObservedObject var coordinator: FeishuBridgeCoordinator
    let onClose: () -> Void

    @StateObject private var sessionObserver = FeishuTopicRoutingSessionObserver()
    @State private var searchQuery = ""
    @State private var filterMode: RouteFilterMode = .all
    @State private var collapsedSessionIDs: Set<UUID> = []
    @State private var sheetBanner: (message: String, isError: Bool)? = nil
    @State private var busyPaneIDs: Set<UUID> = []
    @State private var busySessionIDs: Set<UUID> = []

    private enum RouteFilterMode: String {
        case all
        case routed
    }

    private struct TabRowEntry: Identifiable {
        let id: UUID
        let paneID: UUID
        let title: String
        let agentKind: CodingAgent?
        let displayState: FeishuBridgeCoordinator.PaneRouteDisplayState
    }

    private struct SessionGroupEntry: Identifiable {
        let model: WorkspaceModel
        let tabs: [TabRowEntry]
        var id: UUID { model.controlID }
    }

    private var allSessions: [WorkspaceModel] {
        _ = sessionObserver.revision
        _ = coordinator.topicRoutingRevision
        _ = coordinator.paneRoutes
        _ = coordinator.groupBindings
        _ = coordinator.boundTopics
        return coordinator.allWorkspaceModels
    }

    private var summary: (defaultGroups: Int, routedTabs: Int, flatTabs: Int, totalTabs: Int) {
        _ = sessionObserver.revision
        return coordinator.topicRoutingSummary()
    }

    private var canEdit: Bool {
        coordinator.isTopicRoutingEditable
    }

    private var routableChats: [FeishuDiscoveredChat] {
        coordinator.routableTopicChats
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredGroups: [SessionGroupEntry] {
        let q = trimmedQuery.lowercased()
        return allSessions.compactMap { model in
            let sessionMatches = q.isEmpty
                || model.workspaceName.lowercased().contains(q)
                || (model.feishuDefaultRoute?.displayName.lowercased().contains(q) == true)

            let rows: [TabRowEntry] = model.tabs.compactMap { tab in
                let paneID = tab.focused
                guard let pane = model.panes[paneID], !pane.isClosed else { return nil }
                let state = coordinator.paneRouteDisplayState(for: paneID)
                if filterMode == .routed && !state.isRoutedOrFlat { return nil }
                let title = tabDisplayTitle(tab: tab, pane: pane, workspaceName: model.workspaceName)
                if !q.isEmpty && !sessionMatches {
                    let titleHit = title.lowercased().contains(q)
                    let routeHit: Bool = {
                        switch state {
                        case .flatBound(_, let name): return name.lowercased().contains(q)
                        case .bound(let r), .pending(let r): return r.chatName.lowercased().contains(q) || r.chatID.lowercased().contains(q)
                        case .directMessage: return false
                        }
                    }()
                    if !titleHit && !routeHit { return nil }
                }
                return TabRowEntry(
                    id: tab.id,
                    paneID: paneID,
                    title: title,
                    agentKind: detectedAgentKind(for: pane),
                    displayState: state
                )
            }

            if rows.isEmpty && !(q.isEmpty && filterMode == .all) {
                return nil
            }
            return SessionGroupEntry(model: model, tabs: rows)
        }
    }

    private var allSessionsCollapsed: Bool {
        !allSessions.isEmpty && allSessions.allSatisfy { collapsedSessionIDs.contains($0.controlID) }
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader

            Divider()

            filterBar

            Divider()

            if let notice = bannerOrStateNotice {
                sheetNoticeView(notice.message, style: notice.style, dismissible: notice.dismissible)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if filteredGroups.isEmpty {
                        Text(L("No matching sessions or tabs."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 36)
                    } else {
                        ForEach(filteredGroups) { entry in
                            sessionGroupCard(entry)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .opacity(canEdit ? 1.0 : 0.62)

            Divider()

            sheetFooter
        }
        .frame(minWidth: 690, idealWidth: 710, minHeight: 520, idealHeight: 590)
        .background(ink.background ?? Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier("fugue-feishu-topic-routing-sheet")
        .onAppear {
            sessionObserver.bind(to: coordinator, pollWhileActive: true)
            if coordinator.isTopicRoutingEditable, coordinator.routableChatsNeverListed {
                refreshGroups(showSuccessBanner: false)
            }
        }
        .onDisappear {
            sessionObserver.stop()
        }
    }

    // MARK: - Header & Filter Bar

    private var sheetHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(L("Topic Routing"))
                    .font(.system(size: 14, weight: .semibold))
                Text(
                    L(
                        format: "%d sessions · %d open tabs (%d routed to groups)",
                        allSessions.count,
                        summary.totalTabs,
                        summary.routedTabs
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                refreshGroups(showSuccessBanner: true)
            } label: {
                HStack(spacing: 5) {
                    if coordinator.isRefreshingRoutableChats {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    Text(L("Refresh Groups"))
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(SettingsCapsuleButtonStyle())
            .disabled(!canEdit || coordinator.isRefreshingRoutableChats)
            .accessibilityIdentifier("fugue-feishu-topic-routing-refresh")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(L("Filter sessions or tabs…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .accessibilityIdentifier("fugue-feishu-topic-routing-search")
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(ink.field ?? Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
            )

            HStack(spacing: 2) {
                filterPill(
                    title: L(format: "All (%d)", summary.totalTabs),
                    active: filterMode == .all,
                    identifier: "fugue-feishu-topic-routing-filter-all"
                ) {
                    filterMode = .all
                }
                filterPill(
                    title: L(format: "Routed (%d)", summary.routedTabs + summary.flatTabs),
                    active: filterMode == .routed,
                    identifier: "fugue-feishu-topic-routing-filter-routed"
                ) {
                    filterMode = .routed
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            Button(allSessionsCollapsed ? L("Expand All") : L("Collapse All")) {
                if allSessionsCollapsed {
                    collapsedSessionIDs.removeAll()
                } else {
                    collapsedSessionIDs = Set(allSessions.map(\.controlID))
                }
            }
            .buttonStyle(SettingsCapsuleButtonStyle())
            .controlSize(.small)
            .disabled(allSessions.isEmpty)
            .accessibilityIdentifier("fugue-feishu-topic-routing-toggle-collapse")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.015))
    }

    private func filterPill(title: String, active: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    active ? (ink.field ?? Color(nsColor: .textBackgroundColor)) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private enum NoticeStyle {
        case info, warning, error
    }

    private var bannerOrStateNotice: (message: String, style: NoticeStyle, dismissible: Bool)? {
        if let banner = sheetBanner {
            return (banner.message, banner.isError ? .error : .info, true)
        }
        if !coordinator.isTopicRoutingConfigured {
            return (L("Connect a Feishu bot above to configure session default groups and tab topic routing."), .warning, false)
        }
        if !coordinator.isTopicRoutingEditable {
            return (L("Feishu bridge is paused. Enable Feishu above to edit routes; saved routes are shown read-only."), .warning, false)
        }
        if routableChats.isEmpty {
            return (L("No available groups loaded. Existing routes can still be reset to Direct Message or refreshed."), .warning, false)
        }
        return nil
    }

    private func sheetNoticeView(_ message: String, style: NoticeStyle, dismissible: Bool) -> some View {
        let bg: Color = {
            switch style {
            case .error: return Color.red.opacity(0.08)
            case .warning: return Color.orange.opacity(0.08)
            case .info: return Color.primary.opacity(0.035)
            }
        }()
        let border: Color = {
            switch style {
            case .error: return Color.red.opacity(0.30)
            case .warning: return Color.orange.opacity(0.28)
            case .info: return Color.primary.opacity(0.10)
            }
        }()
        let fg: Color = style == .error ? .red : .secondary

        return HStack(alignment: .center, spacing: 8) {
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(fg)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if dismissible {
                Button(L("Dismiss")) {
                    sheetBanner = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(fg.opacity(0.85))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(bg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border, lineWidth: 1))
        .accessibilityIdentifier("fugue-feishu-topic-routing-banner")
    }

    // MARK: - Group Card & Tab Rows

    private func sessionGroupCard(_ entry: SessionGroupEntry) -> some View {
        let model = entry.model
        let isCollapsed = collapsedSessionIDs.contains(model.controlID) && trimmedQuery.isEmpty
        let diffCount = coordinator.existingTabsDifferingFromDefaultCount(in: model)
        let isApplying = busySessionIDs.contains(model.controlID)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if collapsedSessionIDs.contains(model.controlID) {
                        collapsedSessionIDs.remove(model.controlID)
                    } else {
                        collapsedSessionIDs.insert(model.controlID)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        Text(model.workspaceName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Text("\(entry.tabs.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 6)

                Text(L("New tabs:"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                chatPickerMenu(
                    selectedChatID: model.feishuDefaultRoute?.chatID,
                    selectedChatName: model.feishuDefaultRoute?.displayName,
                    selectedChatMode: model.feishuDefaultRoute?.chatMode,
                    disabled: !canEdit || isApplying,
                    allowResetWhenEmpty: model.feishuDefaultRoute != nil
                ) { picked in
                    do {
                        let msg = try coordinator.setSessionDefaultRoute(picked, for: model)
                        sheetBanner = (msg, false)
                    } catch {
                        sheetBanner = (error.localizedDescription, true)
                    }
                }

                Button {
                    applyDefaultToExisting(in: model)
                } label: {
                    HStack(spacing: 4) {
                        if isApplying {
                            ProgressView().controlSize(.mini)
                        }
                        Text(L("Apply to Existing"))
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(SettingsCapsuleButtonStyle())
                .disabled(!canEdit || diffCount == 0 || isApplying)
                .help(L("Apply this session's default group to all open tabs here (skips /bind flat-bound tabs)"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.025))

            if !isCollapsed && !entry.tabs.isEmpty {
                ForEach(entry.tabs) { row in
                    Divider().opacity(0.55)
                    tabRowView(row)
                }
            }
        }
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func tabRowView(_ row: TabRowEntry) -> some View {
        let isBusy = busyPaneIDs.contains(row.paneID)

        return HStack(spacing: 10) {
            HStack(spacing: 7) {
                agentGlyphBadge(row.agentKind)
                Text(row.title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusBadge(for: row.displayState)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isBusy {
                ProgressView().controlSize(.mini)
            }

            switch row.displayState {
            case .flatBound(_, let chatName):
                Button {
                    sheetBanner = (
                        L(format: "Bound to flat group \"%@\" (highest priority). Send /unbind there before routing topics.", chatName),
                        true
                    )
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5))
                        Text(L(format: "Flat · %@", chatName))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

            case .bound(let route), .pending(let route):
                chatPickerMenu(
                    selectedChatID: route.chatID,
                    selectedChatName: route.chatName,
                    selectedChatMode: route.chatMode,
                    disabled: !canEdit || isBusy,
                    allowResetWhenEmpty: true
                ) { picked in
                    routeTab(row, to: picked)
                }

            case .directMessage:
                chatPickerMenu(
                    selectedChatID: nil,
                    selectedChatName: nil,
                    selectedChatMode: nil,
                    disabled: !canEdit || isBusy,
                    allowResetWhenEmpty: false
                ) { picked in
                    routeTab(row, to: picked)
                }
            }
        }
        .padding(.leading, 24)
        .padding(.trailing, 10)
        .padding(.vertical, 7)
    }

    private func chatPickerMenu(
        selectedChatID: String?,
        selectedChatName: String?,
        selectedChatMode: String?,
        disabled: Bool,
        allowResetWhenEmpty: Bool,
        onSelect: @escaping (FeishuDiscoveredChat?) -> Void
    ) -> some View {
        let isDM = selectedChatID == nil
        let labelText = selectedChatName ?? selectedChatID ?? L("Direct Message (Default)")
        let iconName: String = {
            if isDM { return "person" }
            return selectedChatMode == "topic" ? "bubble.left.and.bubble.right" : "person.2"
        }()

        return Menu {
            Button {
                onSelect(nil)
            } label: {
                if isDM {
                    Label(L("Direct Message (Default)"), systemImage: "checkmark")
                } else {
                    Label(L("Direct Message (Default)"), systemImage: "person")
                }
            }

            Divider()

            if routableChats.isEmpty {
                Button(L("No available groups (DMs & scheduled-task groups excluded)")) {}
                    .disabled(true)
            } else {
                ForEach(routableChats) { chat in
                    let isSelected = chat.id == selectedChatID
                    let display = chatMenuItemTitle(chat)
                    Button {
                        onSelect(chat)
                    } label: {
                        if isSelected {
                            Label(display, systemImage: "checkmark")
                        } else {
                            Label(
                                display,
                                systemImage: chat.chatMode == "topic" ? "bubble.left.and.bubble.right" : "person.2"
                            )
                        }
                    }
                }
            }
        } label: {
            Label(labelText, systemImage: iconName)
                .font(.system(size: 11.5))
                .foregroundStyle(isDM ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .tint(isDM ? .secondary : .primary)
        .padding(.leading, 8)
        .padding(.trailing, 20)
        .frame(width: 188, height: 24, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(ink.field ?? Color(nsColor: .textBackgroundColor))
        )
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.trailing, 7)
                .allowsHitTesting(false)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .fixedSize()
        .disabled(disabled || (routableChats.isEmpty && !allowResetWhenEmpty))
    }

    private func chatMenuItemTitle(_ chat: FeishuDiscoveredChat) -> String {
        let base = chat.name.isEmpty ? chat.id : chat.name
        var tags: [String] = []
        if chat.chatMode == "topic" {
            tags.append(L("Topic"))
        }
        if coordinator.isRecentRouteChat(chat.id) {
            tags.append(L("Recent"))
        }
        return tags.isEmpty ? base : "\(base) · \(tags.joined(separator: ", "))"
    }

    private func statusBadge(for state: FeishuBridgeCoordinator.PaneRouteDisplayState) -> some View {
        switch state {
        case .flatBound:
            return AnyView(
                Text(L("Flat /bind"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            )
        case .bound:
            return AnyView(
                HStack(spacing: 4) {
                    Circle().fill(Color.green).frame(width: 5, height: 5)
                    Text(L("Topic active"))
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.green.opacity(0.13), in: Capsule())
            )
        case .pending:
            return AnyView(
                HStack(spacing: 4) {
                    Circle().fill(Color.accentColor.opacity(0.7)).frame(width: 5, height: 5)
                    Text(L("Waiting for agent"))
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
            )
        case .directMessage:
            return AnyView(
                Text(L("DM"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            )
        }
    }

    private func agentGlyphBadge(_ agent: CodingAgent?) -> some View {
        let glyph: String
        let tint: Color
        switch agent {
        case .claude:
            glyph = "C"
            tint = .orange
        case .codex:
            glyph = "X"
            tint = .teal
        case .agy:
            glyph = "A"
            tint = .purple
        case .cursor:
            glyph = "Cu"
            tint = .blue
        case .traex:
            glyph = "T"
            tint = .indigo
        case nil:
            glyph = ">_"
            tint = .secondary
        }
        return Text(glyph)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(tint)
            .frame(width: 18, height: 18)
            .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
    }

    private var sheetFooter: some View {
        HStack {
            Text(L("Tip: Changing a session's default only affects future tabs; click \"Apply to Existing\" to sync open ones."))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 12)
            Button(L("Close")) {
                onClose()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("fugue-feishu-topic-routing-close")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    // MARK: - Actions & Helpers

    private func refreshGroups(showSuccessBanner: Bool) {
        Task {
            let result = await coordinator.refreshRoutableChats()
            if let err = result.errorMessage {
                sheetBanner = (err, true)
            } else if showSuccessBanner {
                sheetBanner = (
                    L(format: "Refreshed Feishu groups (%d available; DMs and scheduled-task groups excluded).", result.count),
                    false
                )
            }
        }
    }

    private func routeTab(_ row: TabRowEntry, to chat: FeishuDiscoveredChat?) {
        let paneID = row.paneID
        guard !busyPaneIDs.contains(paneID) else { return }
        busyPaneIDs.insert(paneID)
        Task {
            defer { busyPaneIDs.remove(paneID) }
            do {
                _ = try await coordinator.routeTabFromSettings(paneID: paneID, to: chat)
                if let chat {
                    let name = chat.name.isEmpty ? chat.id : chat.name
                    sheetBanner = (L(format: "Routed \"%@\" to \"%@\".", row.title, name), false)
                } else {
                    sheetBanner = (L(format: "Reset \"%@\" to Direct Message.", row.title), false)
                }
            } catch {
                sheetBanner = (error.localizedDescription, true)
            }
        }
    }

    private func applyDefaultToExisting(in model: WorkspaceModel) {
        let sessionID = model.controlID
        guard !busySessionIDs.contains(sessionID) else { return }
        busySessionIDs.insert(sessionID)
        Task {
            defer { busySessionIDs.remove(sessionID) }
            let result = await coordinator.applySessionDefaultRouteToExistingTabs(in: model)
            if !result.failed.isEmpty {
                let first = result.failed[0]
                if result.updated > 0 {
                    sheetBanner = (
                        L(format: "Updated %d tab(s), but \"%@\" failed: %@", result.updated, first.tabTitle, first.reason),
                        true
                    )
                } else {
                    sheetBanner = (first.reason, true)
                }
            } else if result.skippedFlat > 0 {
                sheetBanner = (
                    L(format: "Applied \"%@\" default to %d existing tab(s) (skipped %d flat-bound).", model.workspaceName, result.updated, result.skippedFlat),
                    false
                )
            } else {
                sheetBanner = (
                    L(format: "Applied \"%@\" default to %d existing tab(s).", model.workspaceName, result.updated),
                    false
                )
            }
        }
    }

    private func tabDisplayTitle(tab: WorkspaceTab, pane: TerminalPane, workspaceName: String) -> String {
        if let label = tab.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            return label
        }
        let paneTitle = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return paneTitle.isEmpty ? workspaceName : paneTitle
    }

    private func detectedAgentKind(for pane: TerminalPane) -> CodingAgent? {
        if let detected = CodingAgent.detect(programName: pane.programName) {
            return detected
        }
        if let agentStatus = pane.statuses["agent"], agentStatus.state != 0,
           let detected = CodingAgent.detect(programName: agentStatus.app) ?? CodingAgent.detect(text: agentStatus.app) {
            return detected
        }
        if let restored = pane.restoredAgentKind, let kind = CodingAgent(rawValue: restored) {
            return kind
        }
        return nil
    }
}
