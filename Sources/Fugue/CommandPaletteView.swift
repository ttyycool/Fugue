import AppKit
import SwiftUI

struct PaletteSelection {
    private(set) var index = 0
    mutating func reset() { index = 0 }
    mutating func select(_ index: Int) { self.index = max(0, index) }
    func validIndex(count: Int) -> Int? {
        guard count > 0 else { return nil }
        // Delayed hover events must not leave a filtered list without a usable selection.
        return index < count ? index : 0
    }
    mutating func move(_ direction: Int, count: Int) {
        guard count > 0 else { reset(); return }
        index = (((validIndex(count: count) ?? 0) + direction) % count + count) % count
    }
}

/// File icons for palette rows, looked up once per path.
enum PaletteFileIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 4096
        return cache
    }()
    static func icon(_ path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// Lightweight outer shell for the command palette. Keeps the AppKit search field
/// mounted for synchronous focus on `⇧⌘P`, while unmounting the heavy results list,
/// materials, and observers whenever the palette is closed.
struct CommandPalette: View {
    private final class CloseCleanupHandle {
        var workItem: DispatchWorkItem?
        func cancel() { workItem?.cancel(); workItem = nil }
        deinit { workItem?.cancel() }
    }

    final class FieldHandlers {
        var move: ((Int) -> Void)?
        var submit: (() -> Void)?
        var alternate: (() -> Void)?
        var complete: (() -> Bool)?
        func clear() {
            move = nil
            submit = nil
            alternate = nil
            complete = nil
        }
    }

    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var paletteStore: CommandPaletteStore
    var viewportSize: NSSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motionEnabled: Bool { model.animationStyle.allowsMotion(reduceMotion: reduceMotion) }

    init(model: WorkspaceModel, viewportSize: NSSize) {
        self.model = model
        self.paletteStore = model.paletteStore
        self.viewportSize = viewportSize
    }

    @State private var keepMountedForClose = false
    @State private var closeCleanup = CloseCleanupHandle()
    @State private var handlers = FieldHandlers()
    @State private var closingPlaceholder = "Search commands and tabs…"

    private var isExpanded: Bool { model.showPalette || keepMountedForClose }

    private var paletteChip: String? {
        if let subpage = model.paletteSubpage { return subpage.chip.isEmpty ? nil : subpage.chip }
        if model.paletteRenameWorkspace { return "Rename Session" }
        if model.paletteRenameTabID != nil { return "Rename Tab" }
        return nil
    }

    private var livePlaceholder: String {
        if let title = model.paletteRecordingActionTitle { return "Press shortcut for “\(title)”…" }
        if case .renamePane(let id)? = model.paletteSubpage, let pane = model.panes[id] {
            return [pane.displayTitle, pane.titlePath].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if let subpage = model.paletteSubpage { return subpage.placeholder }
        if model.palettePaneTransfer != nil { return "Move pane to tab…" }
        // Build 1853 shows the current name as the placeholder.
        if model.paletteRenameWorkspace {
            let target = model.paletteRenameSessionID.flatMap { model.sessionStore.session(for: $0) } ?? model
            return target.workspaceName
        }
        if let id = model.paletteRenameTabID, let tab = model.tabs.first(where: { $0.id == id }) {
            if let label = tab.label { return label }
            guard let pane = model.panes[tab.focused] else { return "" }
            return [pane.displayTitle, pane.titlePath].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return "Search commands, sessions, and tabs…"
    }

    var body: some View {
        let expanded = isExpanded
        let placeholder = expanded ? L(model.showPalette ? livePlaceholder : closingPlaceholder) : ""
        let headerTheme: TerminalTheme? = expanded
            ? TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance)
            : nil

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let theme = headerTheme {
                    if let chip = paletteChip {
                        // Build 1853 names the page with a chip in the search field.
                        Text(L(chip)).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.foreground.opacity(0.85))
                            .lineLimit(1).fixedSize()
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                            .accessibilityLabel(L(chip))
                    } else if model.paletteRecordingActionID != nil {
                        Button {
                            model.cancelPalette()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Back")
                    } else {
                        Image(systemName: "magnifyingglass").foregroundStyle(theme.secondary)
                    }
                }
                AppKitQueryField(
                    query: $paletteStore.query,
                    dark: model.dark,
                    font: .systemFont(ofSize: 14),
                    placeholder: placeholder,
                    placeholderStyle: .plain,
                    accessibilityLabel: "Command search",
                    accessibilityIdentifier: "command-search",
                    initialFocus: .immediateOnWindowAttach,
                    shouldRefreshAppearance: expanded,
                    active: { model.showPalette && !model.isClosed && model.paletteRecordingActionID == nil },
                    register: { model.paletteSearchField = $0 },
                    onMove: { handlers.move?($0) },
                    onSubmit: { handlers.submit?() },
                    onAlternateSubmit: { handlers.alternate?() },
                    onCancel: { model.cancelPalette() },
                    onComplete: { handlers.complete?() ?? false }
                )
                .frame(height: 20)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background {
                if expanded {
                    RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06))
                }
            }
            .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 4)

            if expanded {
                CommandPaletteBody(
                    model: model,
                    paletteStore: paletteStore,
                    viewportSize: viewportSize,
                    handlers: handlers,
                    closingPlaceholder: $closingPlaceholder,
                    livePlaceholder: { livePlaceholder }
                )
            }
        }
        .frame(width: 330)
        .background {
            if expanded {
                RoundedRectangle(cornerRadius: 14)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(model.dark ? 0.14 : 0.5), lineWidth: 1))
                    .shadow(color: .black.opacity(0.2), radius: 30, y: 12)
            }
        }
        .onExitCommand { model.cancelPalette() }
        .onAppear {
            if model.showPalette {
                closeCleanup.cancel()
                keepMountedForClose = true
                closingPlaceholder = livePlaceholder
            }
        }
        .onChange(of: model.showPalette) { _, shown in
            if shown {
                closeCleanup.cancel()
                keepMountedForClose = true
                closingPlaceholder = livePlaceholder
            } else {
                if motionEnabled && keepMountedForClose {
                    scheduleCloseCleanup()
                } else {
                    clearClosingMount()
                }
            }
        }
        .onChange(of: model.controlID) { _, _ in
            closeCleanup.cancel()
            if !model.showPalette {
                clearClosingMount()
            } else {
                keepMountedForClose = true
            }
        }
        .onDisappear {
            clearClosingMount()
        }
    }

    private func clearClosingMount() {
        closeCleanup.cancel()
        keepMountedForClose = false
        handlers.clear()
    }

    private func scheduleCloseCleanup() {
        closeCleanup.cancel()
        let item = DispatchWorkItem {
            closeCleanup.workItem = nil
            guard !model.showPalette else { return }
            keepMountedForClose = false
            handlers.clear()
        }
        closeCleanup.workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }
}

private struct CommandPaletteBody: View {
    private typealias Command = (String, String, String, () -> Void)

    private struct Action: Identifiable {
        let id: String
        let command: Command
        let subtitle: String?
        let sectionTitle: String?
        let pinKey: String?
        let shortcutActionID: String?
        let staysOpen: Bool
        /// The current value on a palette page: mark it with a check and open the page on it.
        var checked = false
        /// A file icon before the title (Go to Directory rows).
        var icon: NSImage?
        /// What Tab writes into the search field (Go to Directory completes the folder path).
        var completion: String?
        /// Overrides the chevron rule: rows that open another page show one; toggles on a page do not.
        var chevron: Bool?
        /// Dynamic user, filesystem, or brand strings (folder/session/tab/theme/font names) must not pass through `L(...)`.
        var verbatimTitle = false
        var verbatimSubtitle = false
        var verbatimDetail = false
        init(
            _ command: Command,
            id: String? = nil,
            subtitle: String? = nil,
            sectionTitle: String? = nil,
            pinKey: String? = nil,
            shortcutActionID: String? = nil,
            staysOpen: Bool = false,
            checked: Bool = false,
            verbatimTitle: Bool = false,
            verbatimSubtitle: Bool = false,
            verbatimDetail: Bool = false
        ) {
            self.checked = checked
            self.command = command
            self.id = id ?? command.1
            self.subtitle = subtitle
            self.sectionTitle = sectionTitle
            self.pinKey = pinKey
            self.shortcutActionID = shortcutActionID
            self.staysOpen = staysOpen
            self.verbatimTitle = verbatimTitle
            self.verbatimSubtitle = verbatimSubtitle
            self.verbatimDetail = verbatimDetail
        }
    }

    private final class GhosttyEligibilityCache {
        var valid = false
        var value = false
    }

    @ObservedObject var model: WorkspaceModel
    @ObservedObject var paletteStore: CommandPaletteStore
    var viewportSize: NSSize
    let handlers: CommandPalette.FieldHandlers
    @Binding var closingPlaceholder: String
    let livePlaceholder: () -> String

    private var controller: ShortcutController? { model.shortcutController }

    @State private var listHeight: CGFloat = 460
    @State private var hoverLocation: NSPoint?
    @State private var hoveredActionID: String?
    @State private var closingActions: [Action] = []
    @State private var ghosttyEligibility = GhosttyEligibilityCache()
    @State private var closingEmptyMessage = "No Results"

    private var liveEmptyMessage: String {
        if model.paletteRecordingActionID != nil { return "Press any shortcut key combination, or Esc to cancel" }
        if case .choice(let id)? = model.paletteSubpage, let entry = PaletteChoice.ValueEntry(id) {
            return model.paletteQuery.trimmingCharacters(in: .whitespaces).isEmpty ? entry.hint : entry.invalid
        }
        if model.paletteSubpage == .goToDirectory { return "No matching folders" }
        if model.paletteSubpage == .addRemoteHost {
            let trimmed = model.paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Type the address, ssh:// login, or socket path"
            }
            if case .failure(let err) = ParsedRemoteHostAddress.parse(trimmed) {
                return err.localizedDescription
            }
            return "Type the address, ssh:// login, or socket path"
        }
        if model.paletteSubpage == .editRemoteHost {
            return RemoteHostManager.shared.hosts.isEmpty
                ? L("No remote hosts configured")
                : "No matching options"
        }
        if case .renamePane? = model.paletteSubpage { return "Use a single-line pane name (max 128 characters)" }
        if model.paletteSubpage != nil { return "No matching options" }
        if model.palettePaneTransfer != nil { return "No matching tabs" }
        if model.paletteRenameWorkspace {
            return model.workspaceRenameDraft.isEmpty ? "Type a new session name" : "Use a single-line session name (max 128 characters)"
        }
        if model.paletteRenameTabID != nil { return "Use a single-line tab name" }
        return "No Results"
    }

    private var showsPaletteFooter: Bool {
        model.paletteSubpage == nil && !model.paletteRenameWorkspace && model.paletteRenameTabID == nil && model.palettePaneTransfer == nil
    }

    private func subpageActions(_ subpage: PaletteSubpage) -> [Action] {
        let query = model.paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        switch subpage {
        case .goToDirectory:
            return model.goToDirectoryEntries.map { candidate in
                var action = Action(("folder", candidate.name, "", { model.submitGoToDirectory(candidate) }),
                                    id: "directory-\(candidate.path)", sectionTitle: "Go to", verbatimTitle: true)
                action.icon = PaletteFileIcons.icon(candidate.path)
                action.completion = candidate.input
                return action
            }
        case .addRemoteHost:
            guard !query.isEmpty else { return [] }
            guard case .success(let parsed) = ParsedRemoteHostAddress.parse(query) else { return [] }
            let title = model.paletteAddHostConnecting
                ? L("Connecting…")
                : "\(L("Add Remote Host")) “\(query)”"
            let subtitle: String? = model.paletteAddHostError ?? "\(parsed.kind.badgeLabel) · \(parsed.normalizedAddress)"
            var action = Action(
                (FugueCustomSymbols.globeBadgePlus, title, model.paletteAddHostConnecting ? "" : "↩", {
                    model.submitAddRemoteHostFromPalette(query)
                }),
                id: "add-remote-host-submit",
                subtitle: subtitle,
                staysOpen: true
            )
            action.icon = FugueCustomSymbols.nsImage(named: FugueCustomSymbols.globeBadgePlus, pointSize: 14, weight: .regular)
            action.chevron = false
            return [action]
        case .editRemoteHost:
            let manager = RemoteHostManager.shared
            return manager.hosts.compactMap { host in
                let matches = query.isEmpty
                    || host.displayName.localizedCaseInsensitiveContains(query)
                    || host.address.localizedCaseInsensitiveContains(query)
                guard matches else { return nil }
                return Action(
                    ("pencil", host.displayName, "", { [weak model] in
                        model?.showPalette = false
                        AddRemoteHostWindowController.shared.presentEdit(
                            host: host,
                            over: model?.window ?? NSApp.keyWindow
                        )
                    }),
                    id: "edit-remote-host-\(host.id.uuidString)",
                    subtitle: host.address
                )
            }
        case .newSessionOnHost:
            let manager = RemoteHostManager.shared
            func matches(_ candidates: [String]) -> Bool {
                query.isEmpty || candidates.contains { $0.localizedCaseInsensitiveContains(query) }
            }
            var rows: [Action] = []
            if matches([L("This Mac"), "This Mac", "local", "mac", "本机"]) {
                rows.append(Action(
                    ("laptopcomputer", L("This Mac"), "", {
                        model.showPalette = false
                        _ = model.createSession()
                    }),
                    id: "new-session-host-local",
                    subtitle: L("Create a session on This Mac")
                ))
            }
            for host in manager.hosts where matches([host.displayName, host.address, host.kind.badgeLabel, "remote", "远程"]) {
                let state = manager.state(for: host.id)
                let online = state.isConnected
                let subtitle = online
                    ? "\(L("Connected")) · \(host.address)"
                    : "\(L("Offline · Reconnect & create session")) · \(host.address)"
                let hostID = host.id
                rows.append(Action(
                    ("globe", host.displayName, online ? "●" : "", {
                        model.showPalette = false
                        RemoteHostManager.shared.createSessionOrReconnect(on: hostID)
                    }),
                    id: "new-session-host-\(hostID.uuidString)",
                    subtitle: subtitle
                ))
            }
            if matches([L("Add Remote Host…"), "Add Remote Host", "add", "new", "添加"]) {
                var addAction = Action(
                    (FugueCustomSymbols.globeBadgePlus, L("Add Remote Host…"), "", {
                        model.openNestedPaletteSubpage(.addRemoteHost)
                    }),
                    id: "new-session-host-add",
                    sectionTitle: L("New"),
                    staysOpen: true
                )
                addAction.icon = FugueCustomSymbols.nsImage(named: FugueCustomSymbols.globeBadgePlus, pointSize: 14, weight: .regular)
                rows.append(addAction)
            }
            return rows
        case .renamePane(let id):
            let draft = model.paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard model.panes[id] != nil, PaneLabelRules.valid(draft) else { return [] }
            return [Action(("pencil", draft.isEmpty ? "Restore Default Title" : "Rename to “\(draft)”", "↩", {
                model.submitPaneRename(id, draft: draft)
            }), id: "rename-pane")]
        case .moveTab(let tabID):
            guard model.tabs.contains(where: { $0.id == tabID }) else { return [] }
            func matches(_ title: String) -> Bool { query.isEmpty || title.localizedCaseInsensitiveContains(query) }
            let targets = model.tabMoveDestinations
            var rows: [Action] = []
            for (session, here) in targets.here.map({ ($0, true) }) + targets.elsewhere.map({ ($0, false) }) where matches(session.workspaceName) {
                rows.append(Action((here ? "rectangle.stack" : "macwindow", session.workspaceName, "", { [weak session] in
                    model.showPalette = false
                    guard let session, model.moveTab(tabID, to: session) else { return }
                    session.selectSession(session.controlID)
                }), id: "move-tab-\(session.controlID.uuidString)", sectionTitle: here ? "This Window" : "Other Windows", verbatimTitle: true))
            }
            if model.tabs.count > 1, matches("New Session") {
                rows.append(Action(("rectangle.stack.badge.plus", "New Session", "", {
                    model.showPalette = false; model.moveTabToNewSession(tabID)
                }), id: "move-tab-new-session", sectionTitle: "New"))
            }
            if model.canPresentTab(tabID), matches("New Window") {
                rows.append(Action(("macwindow.badge.plus", "New Window", "", {
                    model.showPalette = false; model.presentTab(tabID)
                }), id: "move-tab-new-window", sectionTitle: "New"))
            }
            return rows
        case .agentRelay(let sourcePaneID):
            guard let sourcePane = model.panes[sourcePaneID], !sourcePane.isClosed else { return [] }
            let prefs = model.agentRelayPreferences
            let activeRole = prefs.defaultRole
            let suggestedTarget = AgentRelayHarness.suggestedTarget(for: sourcePane, preferred: prefs.defaultTarget)

            // Parse optional leading agent token (e.g. "codex implement the handler") vs free-form handoff instruction
            let tokens = query.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
            let explicitFilterHarness = tokens.first.flatMap(AgentRelayHarness.parse)
            let customNote: String
            if explicitFilterHarness != nil {
                customNote = tokens.count > 1 ? tokens[1] : ""
            } else {
                customNote = query
            }
            let noteSummary = customNote.isEmpty ? L(activeRole.label) : "“\(customNote)”"
            let roleBadge = L(activeRole.badge)

            var rows: [Action] = []

            // 1. Sibling pane handoff (when the current tab already has another pane open)
            let siblings = model.siblingPanes(for: sourcePaneID)
            for sibling in siblings {
                let siblingAgent = AgentRelayHarness.detect(from: sibling) ?? suggestedTarget
                let title = L(format: "Send Handoff to Sibling Pane (%@)", sibling.displayTitle)
                let siblingID = sibling.id
                var action = Action(
                    ("arrow.left.arrow.right.square", title, roleBadge, {
                        if model.showPalette { model.showPalette = false }
                        Task { @MainActor in
                            _ = await model.performAgentRelayAsync(
                                from: sourcePaneID,
                                to: siblingAgent,
                                disposition: .siblingPane,
                                role: activeRole,
                                customInstruction: customNote,
                                targetSiblingPaneID: siblingID
                            )
                        }
                    }),
                    id: "relay-sibling-\(sibling.id.uuidString)",
                    subtitle: noteSummary,
                    sectionTitle: "Sibling Pane"
                )
                action.chevron = false
                rows.append(action)
            }

            // 2. Split Right & Relay (ordered with suggested/matched agent first)
            let orderedHarnesses: [AgentRelayHarness] = {
                let prioritized = explicitFilterHarness ?? suggestedTarget
                return [prioritized] + AgentRelayHarness.allCases.filter { $0 != prioritized }
            }()

            for (idx, harness) in orderedHarnesses.enumerated() {
                if let explicitFilterHarness, customNote.isEmpty, harness != explicitFilterHarness { continue }
                let detail = (idx == 0 && siblings.isEmpty) ? "↩" : roleBadge
                var action = Action(
                    (harness.symbol, L(format: "Relay to %@ in Split Pane", harness.label), detail, {
                        if model.showPalette { model.showPalette = false }
                        Task { @MainActor in
                            _ = await model.performAgentRelayAsync(
                                from: sourcePaneID,
                                to: harness,
                                disposition: .splitRight,
                                role: activeRole,
                                customInstruction: customNote
                            )
                        }
                    }),
                    id: "relay-split-\(harness.rawValue)",
                    subtitle: noteSummary,
                    sectionTitle: "Split Right"
                )
                action.chevron = false
                rows.append(action)
            }

            // 3. New Tab & Relay
            for harness in orderedHarnesses {
                if let explicitFilterHarness, customNote.isEmpty, harness != explicitFilterHarness { continue }
                var action = Action(
                    ("plus.square.on.square", L(format: "Relay to %@ in New Tab", harness.label), roleBadge, {
                        if model.showPalette { model.showPalette = false }
                        Task { @MainActor in
                            _ = await model.performAgentRelayAsync(
                                from: sourcePaneID,
                                to: harness,
                                disposition: .newTab,
                                role: activeRole,
                                customInstruction: customNote
                            )
                        }
                    }),
                    id: "relay-tab-\(harness.rawValue)",
                    subtitle: noteSummary,
                    sectionTitle: "New Tab"
                )
                action.chevron = false
                rows.append(action)
            }

            // 3b. Relay Chain Feedback & Side-by-Side Parallel Comparison
            if let partnerInfo = model.relayPartnerPane(for: sourcePaneID) {
                var returnAction = Action(
                    ("arrow.uturn.backward.circle", L(format: "Return Findings to %@", partnerInfo.partner.displayTitle), L("Relay Loop"), {
                        if model.showPalette { model.showPalette = false }
                        Task { @MainActor in
                            _ = await model.returnRelayFindingsToPartnerAsync(
                                from: sourcePaneID,
                                customInstruction: customNote
                            )
                        }
                    }),
                    id: "relay-return-partner",
                    subtitle: noteSummary,
                    sectionTitle: "Multi-Agent Fusion"
                )
                returnAction.chevron = false
                rows.append(returnAction)
            }

            var parallelAction = Action(
                ("rectangle.split.3x1", "Compare Claude Code & Codex Side-by-Side", roleBadge, {
                    if model.showPalette { model.showPalette = false }
                    Task { @MainActor in
                        _ = await model.performParallelAgentComparisonAsync(
                            from: sourcePaneID,
                            primary: .claude,
                            secondary: .codex,
                            role: activeRole,
                            customInstruction: customNote
                        )
                    }
                }),
                id: "relay-parallel-compare",
                subtitle: noteSummary,
                sectionTitle: "Multi-Agent Fusion"
            )
            parallelAction.chevron = false
            rows.append(parallelAction)

            // 4. Handoff Role Presets (stay open in palette so user can switch role then press Return)
            for role in AgentRelayRolePreset.allCases {
                let localizedBadge = L(role.badge)
                let roleDetail = activeRole == role ? "✓ \(localizedBadge)" : localizedBadge
                var action = Action(
                    (role.symbol, L(format: "Role: %@", L(role.label)), roleDetail, {
                        var next = model.agentRelayPreferences
                        next.defaultRole = role
                        model.agentRelayPreferences = next
                    }),
                    id: "relay-role-\(role.rawValue)",
                    sectionTitle: "Handoff Role",
                    staysOpen: true
                )
                action.chevron = false
                rows.append(action)
            }

            // 5. Copy Handoff Markdown Packet
            var copyAction = Action(
                ("doc.on.doc", "Copy Handoff Packet (.fugue/relay/latest.md)", "", {
                    if model.showPalette { model.showPalette = false }
                    Task { @MainActor in
                        _ = await model.copyAgentRelayPacketAsync(
                            from: sourcePaneID,
                            target: explicitFilterHarness ?? suggestedTarget,
                            role: activeRole,
                            customInstruction: customNote
                        )
                    }
                }),
                id: "relay-copy-packet",
                subtitle: sourcePane.displayPath,
                sectionTitle: "Export"
            )
            copyAction.chevron = false
            rows.append(copyAction)

            return rows
        case .activityStatus(let state):
            let policy = model.notifications[state]
            func toggle(_ title: String, _ key: WritableKeyPath<ProgramActivityPolicy, Bool>) -> Action {
                var action = Action(("switch.2", title, policy[keyPath: key] ? "On" : "Off", {
                    var next = model.notifications
                    next[state][keyPath: key].toggle()
                    model.notifications = next
                }), id: "status-\(state.id)-\(title)", staysOpen: true)
                action.chevron = false
                return action
            }
            var rows = [toggle("Enable status", \.enabled), toggle("Show activity in tabs", \.tabs),
                        toggle("Show system notifications", \.notifications), toggle("Badge Dock icon", \.dockBadge),
                        toggle("Play sound", \.sound)]
            if policy.sound {
                rows.append(Action(("speaker.wave.2", "Sound", model.notifications.selectedSound(state).label, {
                    model.openNestedPaletteSubpage(.activitySound(state))
                }), id: "status-\(state.id)-sound", staysOpen: true))
            }
            return rows.filter { query.isEmpty || $0.command.1.localizedCaseInsensitiveContains(query) }
        case .activitySound(let state):
            let current = model.notifications.selectedSound(state)
            return ProgramActivitySound.allCases.filter { query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }.map { sound in
                var action = Action(("speaker.wave.2", sound.label, "", {
                    var next = model.notifications
                    next[state].soundChoice = sound
                    model.notifications = next
                    model.playActivitySound(sound)
                    model.openNestedPaletteSubpage(.activityStatus(state))
                }), id: "status-\(state.id)-sound-\(sound.id)", staysOpen: true, checked: sound == current)
                action.chevron = false
                return action
            }
        case .changeShortcut:
            return shortcutPageActions(query)
        case .choice(let id):
            let verbatimChoice = ["terminalFont", "lightTheme", "darkTheme"].contains(id)
            var rows = model.paletteChoices(id).filter { query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }.enumerated().map { offset, option in
                Action(("circle", option.label, option.detail, option.apply), id: "subpage-\(id)-\(offset)", checked: option.selected, verbatimTitle: verbatimChoice)
            }
            if !query.isEmpty, let typed = model.paletteValueOption(id, query: query) {
                rows.append(Action(("checkmark.circle", typed.label, "↩", typed.apply), id: "subpage-\(id)-value"))
            }
            return rows
        case .theme:
            return model.paletteThemes(dark: model.dark).filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }.map { theme in
                let isCurrent = theme.id == model.themeID
                return Action(
                    ("paintpalette", theme.name, "", {
                        var selection = model.themeSelection
                        if model.dark { selection.dark = theme.id } else { selection.light = theme.id }
                        model.themeSelection = selection
                    }),
                    id: "subpage-theme-\(theme.id)", checked: isCurrent, verbatimTitle: true
                )
            }
        case .colorScheme:
            return WorkspaceColorScheme.allCases.compactMap { scheme -> Action? in
                let label = scheme == .auto ? "Auto (System)" : scheme.rawValue.capitalized
                guard query.isEmpty || label.localizedCaseInsensitiveContains(query) else { return nil }
                let isCurrent = model.colorScheme == scheme
                return Action(
                    ("circle.lefthalf.filled", label, "", {
                        model.colorScheme = scheme
                    }),
                    id: "subpage-scheme-\(scheme.rawValue)", checked: isCurrent
                )
            }
        case .interfaceStyle:
            return WorkspaceInterfaceAppearance.Style.allCases.compactMap { style -> Action? in
                guard query.isEmpty || style.label.localizedCaseInsensitiveContains(query) else { return nil }
                let isCurrent = model.interfaceAppearance.style == style
                return Action(
                    ("sparkles.rectangle.stack", style.label, "", {
                        var next = model.interfaceAppearance
                        next.style = style
                        model.interfaceAppearance = next
                    }),
                    id: "subpage-interface-\(style.rawValue)", checked: isCurrent
                )
            }
        case .cursorStyle:
            return TerminalCursorStyle.allCases.compactMap { cursor -> Action? in
                guard query.isEmpty || cursor.label.localizedCaseInsensitiveContains(query) else { return nil }
                let isCurrent = model.terminalBehavior.cursor.style == cursor
                return Action(
                    ("character.cursor.ibeam", cursor.label, "", {
                        var next = model.terminalBehavior
                        next.cursor.style = cursor
                        model.terminalBehavior = next
                    }),
                    id: "subpage-cursor-\(cursor.rawValue)", checked: isCurrent
                )
            }
        case .optionKey:
            return TerminalOptionKey.allCases.compactMap { opt -> Action? in
                guard query.isEmpty || opt.label.localizedCaseInsensitiveContains(query) else { return nil }
                let isCurrent = model.terminalInput.optionKey == opt
                return Action(
                    ("option", opt.label, "", {
                        var next = model.terminalInput
                        next.optionKey = opt
                        model.terminalInput = next
                    }),
                    id: "subpage-option-\(opt.rawValue)", checked: isCurrent
                )
            }
        }
    }

    /// Build 1853's Change Shortcut page: Settings › Shortcuts' sections and titles, each with its
    /// first shortcut ("None" when unbound); choosing a row records a new shortcut.
    private func shortcutPageActions(_ query: String) -> [Action] {
        guard let controller else { return [] }
        let known = Dictionary(controller.search("").map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [Action] = []
        func add(_ id: String, _ title: String, section: String) {
            guard controller.canRecord(id), query.isEmpty || title.localizedCaseInsensitiveContains(query) else { return }
            let keys = controller.sequence(for: id).map(\.label).joined(separator: " ")
            rows.append(Action(("keyboard", title, keys.isEmpty ? "None" : keys, {
                model.beginPaletteShortcutRecording(actionID: id, title: title)
            }), id: "shortcut-\(id)", sectionTitle: section, staysOpen: true))
        }
        for section in ShortcutCatalog.paletteSections {
            for item in section.items {
                switch item {
                case .action(let id, let title, _):
                    if let action = known[id] { add(id, title ?? action.title, section: section.title) }
                case .group(_, let variants):
                    for variant in variants where !variant.readOnly { if let id = variant.id, known[id] != nil { add(id, variant.argument, section: section.title) } }
                case .argumentsOnly: break
                }
            }
        }
        return rows
    }

    private var availableActions: [Action] {
        if let recordingID = model.paletteRecordingActionID {
            var items: [Action] = []
            if controller?.isCustomized(recordingID) == true {
                items.append(Action(
                    ("arrow.counterclockwise", "Reset to Default Shortcut", "↩", {
                        controller?.setBindings(nil, for: recordingID)
                        model.finishPaletteShortcutRecording()
                    }),
                    id: "recording-reset-\(recordingID)",
                    staysOpen: true
                ))
            }
            items.append(Action(
                ("xmark", "Cancel Shortcut Recording", "⎋", {
                    model.finishPaletteShortcutRecording()
                }),
                id: "recording-cancel-\(recordingID)",
                staysOpen: true
            ))
            return items
        }
        if let subpage = model.paletteSubpage {
            return Self.headingSectionsOnce(subpageActions(subpage))
        }
        if model.palettePaneTransfer != nil {
            return model.paneTabDestinations.filter {
                model.paletteQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(model.paletteQuery)
            }.map { destination in
                Action(("rectangle.on.rectangle", destination.title, "↩", { model.submitPaneTabDestination(destination.id) }),
                       id: destination.id.uuidString, verbatimTitle: true)
            }
        }
        if model.paletteRenameWorkspace {
            // Build 1853 lists no row until a name is typed.
            return model.canSubmitWorkspaceRename && !model.workspaceRenameDraft.isEmpty ? [Action(("pencil", model.workspaceRenameActionTitle, "↩", { model.submitWorkspaceRename() }))] : []
        }
        if model.paletteRenameTabID != nil {
            return model.canSubmitTabRename ? [Action(("pencil", model.tabRenameActionTitle, "↩", { model.submitTabRename() }))] : []
        }

        struct BuiltInSpec {
            let symbol: String
            let title: String
            let fallbackShortcut: String
            let pinKey: String
            let shortcutID: String?
            let staysOpen: Bool
            let keywords: [String]
            let section: String?
            let action: () -> Void
            init(_ symbol: String, _ title: String, _ fallbackShortcut: String, pinKey: String, shortcutID: String? = nil, staysOpen: Bool = false, keywords: [String] = [], section: String? = nil, action: @escaping () -> Void) {
                self.section = section
                self.symbol = symbol
                self.title = title
                self.fallbackShortcut = fallbackShortcut
                self.pinKey = pinKey
                self.shortcutID = shortcutID
                self.staysOpen = staysOpen
                self.keywords = keywords
                self.action = action
            }
        }

        let liveSessionCount = model.sessionStore.sessions.filter { !$0.isClosed }.count
        // Root list in installed reference version 0.1.0 (1758) order (Fixtures/reference-palette-1758.txt);
        // remote, server and update entries are left out.
        func send(_ selector: Selector) { NSApp.sendAction(selector, to: nil, from: nil) }
        func choice(_ title: String, _ id: String, _ symbol: String = "chevron.right.circle") -> BuiltInSpec {
            BuiltInSpec(symbol, title, "", pinKey: "choice." + id, staysOpen: true) { model.openPaletteSubpage(.choice(id)) }
        }
        func toggle(_ on: Bool, _ enable: String, _ disable: String, _ pin: String, _ symbol: String = "switch.2", _ action: @escaping () -> Void) -> BuiltInSpec {
            BuiltInSpec(symbol, on ? disable : enable, "", pinKey: pin, action: action)
        }
        let specs: [BuiltInSpec] = [
            BuiltInSpec("arrow.left.arrow.right.square", "Change Session…", "⌘K", pinKey: "changeSession", shortcutID: "changeSession") { model.toggleSessionPopup() },
            BuiltInSpec("pencil", "Rename Session", "", pinKey: "renameWorkspace", shortcutID: "renameWorkspace", staysOpen: true, keywords: ["Rename Workspace"]) { model.renameWorkspace() },
            BuiltInSpec("pencil", "Rename Tab", "", pinKey: "renameTab", shortcutID: "renameTab", staysOpen: true) { model.renameTab() },
            BuiltInSpec("rectangle.stack.badge.plus", "New Session", "⇧⌘N", pinKey: "newSession", shortcutID: "newSession") { model.createSessionOnCurrentHost() },
            BuiltInSpec("rectangle.stack.badge.plus", "New Session on Host…", "⌥⇧⌘N", pinKey: "newSessionOnHost", staysOpen: true, keywords: ["new", "session", "create", "add", "host", "remote", "server", "machine", "choose", "新建", "会话", "远程", "主机"]) { model.openPaletteSubpage(.newSessionOnHost) },
            BuiltInSpec("laptopcomputer", "New Local Session", "", pinKey: "newLocalSession", keywords: ["new", "session", "local", "this mac", "本机", "本地"]) { _ = model.createSession() },
            BuiltInSpec(FugueCustomSymbols.globeBadgePlus, "Add Remote Host…", "", pinKey: "addRemoteHost", staysOpen: true, keywords: ["host", "remote", "add", "server", "machine", "url", "http", "https", "ssh", "connect"]) { model.openPaletteSubpage(.addRemoteHost) },
            BuiltInSpec("pencil", "Edit Remote Host…", "", pinKey: "editRemoteHost", staysOpen: true, keywords: ["edit", "rename", "host", "remote", "server", "machine", "label", "name", "编辑", "改名", "重命名", "远程主机"]) { model.openPaletteSubpage(.editRemoteHost) },
            BuiltInSpec("globe", "Manage Remote Hosts…", "", pinKey: "manageRemoteHosts", keywords: ["Remote Hosts", "SSH", "Settings"]) { send(#selector(AppDelegate.manageRemoteHosts(_:))) },
            BuiltInSpec("plus", "New Tab", "⌘T", pinKey: "newTab", shortcutID: "newTab") { model.newTab() },
            BuiltInSpec("folder.badge.gearshape", "Go to Directory…", "⇧⌘G", pinKey: "goToDirectory", shortcutID: "goToDirectory", staysOpen: true) { model.goToDirectory() },
            BuiltInSpec("macwindow.badge.plus", "New Window", "⌘N", pinKey: "newWindow", shortcutID: "newWindow") { send(#selector(AppDelegate.newWindow(_:))) },
            BuiltInSpec("arrow.left.square", "Show Previous Tab", "⌃⇧⇥", pinKey: "previousTab", shortcutID: "previousTab") { model.nextTab(-1) },
            BuiltInSpec("arrow.right.square", "Show Next Tab", "⌃⇥", pinKey: "nextTab", shortcutID: "nextTab") { model.nextTab() },
            BuiltInSpec("arrow.left.to.line", "Move Tab Backward", "⌃⇧⇞", pinKey: "moveTabLeft", shortcutID: "moveTabLeft") { model.moveTab(-1) },
            BuiltInSpec("arrow.right.to.line", "Move Tab Forward", "⌃⇧⇟", pinKey: "moveTabRight", shortcutID: "moveTabRight") { model.moveTab(1) },
            BuiltInSpec("macwindow.on.rectangle", "Move Tab to New Window", "", pinKey: "moveTabToWindow", shortcutID: "moveTabToWindow") { model.presentTab() },
            BuiltInSpec("arrow.up.right.square", "Move Tab to…", "", pinKey: "moveTabTo", staysOpen: true) { if let id = model.selectedTab { model.openPaletteSubpage(.moveTab(id)) } },
            BuiltInSpec("xmark.square", "Close Tab", "⌥⌘W", pinKey: "closeTab", shortcutID: "closeTab") { if let id = model.selectedTab { model.requestCloseTab(id) } },
            BuiltInSpec("xmark.square.fill", "Close Other Tabs", "", pinKey: "closeOtherTabs", shortcutID: "closeOtherTabs") { model.requestCloseOtherTabs() },
            BuiltInSpec("arrow.left.square", "Previous Session", "", pinKey: "previousSession", shortcutID: "previousSession") { model.nextSession(-1) },
            BuiltInSpec("arrow.right.square", "Next Session", "", pinKey: "nextSession", shortcutID: "nextSession") { model.nextSession(1) },
            BuiltInSpec("arrow.clockwise", "Refresh Sessions", "⌘R", pinKey: "refreshSessions", shortcutID: "refreshSessions") { send(#selector(AppDelegate.refreshSessions(_:))) },
            BuiltInSpec("rectangle.stack", "Collapse Other Sessions", "", pinKey: "collapseOtherSessions", shortcutID: "collapseOtherSessions") { model.collapseOtherSessions(keeping: model.controlID) },
            BuiltInSpec("xmark.square", "Close Session", "", pinKey: "closeSession", shortcutID: "closeSession") { model.requestCloseSession(model.controlID) },
            BuiltInSpec("macwindow", "Close Window", "⇧⌘W", pinKey: "closeWindow", shortcutID: "closeWindow") { model.window?.performClose(nil) },
            BuiltInSpec("arrow.up.left.and.arrow.down.right", model.window?.styleMask.contains(.fullScreen) == true ? "Exit Full Screen" : "Enter Full Screen", "⌃⌘F", pinKey: "toggleFullScreen", shortcutID: "toggleFullScreen") { model.window?.toggleFullScreen(nil) },
            BuiltInSpec("rectangle.split.2x1", "Split Pane Left", "⇧⌘←", pinKey: "splitLeft", shortcutID: "splitLeft", section: "Pane") { model.split(.left) },
            BuiltInSpec("rectangle.split.2x1", "Split Pane Right", "⌘D", pinKey: "splitColumns", shortcutID: "splitColumns", section: "Pane") { model.split(.columns) },
            BuiltInSpec("rectangle.split.1x2", "Split Pane Up", "⇧⌘↑", pinKey: "splitUp", shortcutID: "splitUp", section: "Pane") { model.split(.up) },
            BuiltInSpec("rectangle.split.1x2", "Split Pane Down", "⇧⌘D", pinKey: "splitRows", shortcutID: "splitRows", section: "Pane") { model.split(.rows) },
            BuiltInSpec("rectangle.split.2x2", "Split Pane Best Fit", "⌘↩", pinKey: "splitBestFit", shortcutID: "splitBestFit", section: "Pane") { model.splitBestFit() },
            BuiltInSpec("rectangle.on.rectangle", model.focusedPane.flatMap { model.floatingGroup(for: $0.id) } == nil ? "Float Pane" : "Dock Pane", "⌥⌘↩", pinKey: "floatPane", shortcutID: "floatPane", section: "Pane") { model.toggleFloating() },
            BuiltInSpec("menubar.dock.rectangle", "Minimize Floating Window", "⌥⌘M", pinKey: "minimizeFloating", shortcutID: "minimizeFloating", section: "Pane") { model.toggleMinimizeFloating() },
            BuiltInSpec("menubar.dock.rectangle", "Minimize Floating Windows", "⌥⇧⌘↩", pinKey: "minimizeAllFloating", shortcutID: "minimizeAllFloating", section: "Pane") { model.toggleMinimizeAllFloating() },
            BuiltInSpec("arrow.up.left.and.arrow.down.right", "Zoom Pane", "⇧⌘↩", pinKey: "zoomPane", shortcutID: "zoomPane", section: "Pane") { model.zoom() },
            BuiltInSpec("arrow.left", "Focus Pane Left", "⌥⌘←", pinKey: "focusPaneDirection.0", shortcutID: "focusPaneDirection.0", section: "Pane") { model.focusPane(.left) },
            BuiltInSpec("arrow.right", "Focus Pane Right", "⌥⌘→", pinKey: "focusPaneDirection.1", shortcutID: "focusPaneDirection.1", section: "Pane") { model.focusPane(.right) },
            BuiltInSpec("arrow.up", "Focus Pane Up", "⌥⌘↑", pinKey: "focusPaneDirection.2", shortcutID: "focusPaneDirection.2", section: "Pane") { model.focusPane(.up) },
            BuiltInSpec("arrow.down", "Focus Pane Down", "⌥⌘↓", pinKey: "focusPaneDirection.3", shortcutID: "focusPaneDirection.3", section: "Pane") { model.focusPane(.down) },
            BuiltInSpec("arrow.backward", "Focus Previous Pane", "⌘[", pinKey: "previousPane", shortcutID: "previousPane", section: "Pane") { model.nextPane(-1) },
            BuiltInSpec("arrow.forward", "Focus Next Pane", "⌘]", pinKey: "nextPane", shortcutID: "nextPane", section: "Pane") { model.nextPane() },
            BuiltInSpec("arrow.left.square", "Move Pane Left", "⌥⇧⌘←", pinKey: "movePaneDirection.0", shortcutID: "movePaneDirection.0", section: "Pane") { model.movePane(.left) },
            BuiltInSpec("arrow.right.square", "Move Pane Right", "⌥⇧⌘→", pinKey: "movePaneDirection.1", shortcutID: "movePaneDirection.1", section: "Pane") { model.movePane(.right) },
            BuiltInSpec("arrow.up.square", "Move Pane Up", "⌥⇧⌘↑", pinKey: "movePaneDirection.2", shortcutID: "movePaneDirection.2", section: "Pane") { model.movePane(.up) },
            BuiltInSpec("arrow.down.square", "Move Pane Down", "⌥⇧⌘↓", pinKey: "movePaneDirection.3", shortcutID: "movePaneDirection.3", section: "Pane") { model.movePane(.down) },
            BuiltInSpec("rectangle.on.rectangle.angled", "Move Pane to New Tab", "", pinKey: "movePaneToNewTab", shortcutID: "movePaneToNewTab", section: "Pane") { model.movePaneToNewTab() },
            BuiltInSpec("arrow.turn.up.right", "Move Pane to Tab…", "", pinKey: "movePaneToTab", shortcutID: "movePaneToTab", staysOpen: true, section: "Pane") { model.choosePaneTabDestination() },
            BuiltInSpec("rectangle.split.3x1", "Balance Splits", "", pinKey: "balanceSplits", shortcutID: "balanceSplits", section: "Pane") { model.balanceSplits() },
            BuiltInSpec("xmark", "Close Pane", "⌘W", pinKey: "closePane", shortcutID: "closePane", section: "Pane") { model.requestClosePane() },
            // Build 1853 lists Close Other Panes in the Pane section while the tab has more than one pane.
            BuiltInSpec("xmark.rectangle", "Close Other Panes", "", pinKey: "closeOtherPanes", shortcutID: "closeOtherPanes", section: "Pane") { model.requestCloseOtherPanes() },
            BuiltInSpec("magnifyingglass", "Find…", "⌘F", pinKey: "find", shortcutID: "find", section: "Pane") { model.find() },
            BuiltInSpec("arrow.up.to.line", "Jump to Previous Prompt", "⌘↑", pinKey: "jumpToPreviousPrompt", shortcutID: "jumpToPreviousPrompt", section: "Pane") { model.jumpToPrompt(-1) },
            BuiltInSpec("arrow.down.to.line", "Jump to Next Prompt", "⌘↓", pinKey: "jumpToNextPrompt", shortcutID: "jumpToNextPrompt", section: "Pane") { model.jumpToPrompt(1) },
            BuiltInSpec("folder.badge.plus", "Insert Path…", "⌃⌘I", pinKey: "insertPath", shortcutID: "insertPath", section: "Pane") { model.insertPath() },
            BuiltInSpec("number", "Copy Pane ID", "", pinKey: "copyPaneID", shortcutID: "copyPaneID", section: "Pane") { send(#selector(AppDelegate.copyPaneID(_:))) },
            BuiltInSpec("clear", "Clear Terminal", "", pinKey: "clearTerminal", shortcutID: "clearTerminal", section: "Pane") { model.focusedPane?.view?.clearTerminal() },
            BuiltInSpec("arrow.counterclockwise", "Reset Terminal", "", pinKey: "resetTerminal", shortcutID: "resetTerminal", section: "Pane") { model.focusedPane?.view?.resetTerminal() },
            // Build 1853 adds these pane actions to the palette.
            BuiltInSpec("doc.on.doc", "Copy from Pane", "", pinKey: "copyFromPane", shortcutID: "copyFromPane", section: "Pane") { send(#selector(AppDelegate.copyFromPane(_:))) },
            BuiltInSpec("doc.on.clipboard", "Paste into Pane", "", pinKey: "pasteIntoPane", shortcutID: "pasteIntoPane", section: "Pane") { send(#selector(AppDelegate.pasteIntoPane(_:))) },
            BuiltInSpec("selection.pin.in.out", "Select All in Pane", "", pinKey: "selectAllInPane", shortcutID: "selectAllInPane", section: "Pane") { send(#selector(AppDelegate.selectAllInPane(_:))) },
            BuiltInSpec("pencil", "Rename Pane", "", pinKey: "renamePane", shortcutID: "renamePane", staysOpen: true, section: "Pane") { send(#selector(AppDelegate.renamePane(_:))) },
            BuiltInSpec("arrow.triangle.branch", "Relay to Agent…", "⌥⌘R", pinKey: "agentRelay", shortcutID: "agentRelay", staysOpen: true, keywords: ["handoff", "relay", "t3code", "claude", "codex", "traex", "trae", "agy", "antigravity", "cursor", "agent", "fusion"], section: "Pane") { send(#selector(AppDelegate.relayToAgent(_:))) },
            BuiltInSpec("plus.rectangle.on.rectangle", "New Floating Pane", "", pinKey: "newFloatingPane", shortcutID: "newFloatingPane", section: "Pane") { send(#selector(AppDelegate.newFloatingPane(_:))) },
            BuiltInSpec("chevron.up.2", "Scroll Page Up", "", pinKey: "scrollFocusedPageUp", shortcutID: "scrollFocusedPageUp", section: "Pane") { send(#selector(AppDelegate.scrollFocusedPageUp(_:))) },
            BuiltInSpec("chevron.down.2", "Scroll Page Down", "", pinKey: "scrollFocusedPageDown", shortcutID: "scrollFocusedPageDown", section: "Pane") { send(#selector(AppDelegate.scrollFocusedPageDown(_:))) },
            BuiltInSpec("swatchpalette", "Change Theme", "", pinKey: "subpage.theme", staysOpen: true) { model.openPaletteSubpage(.theme) },
            BuiltInSpec("square.and.arrow.down", "Migrate theme from Ghostty config", "", pinKey: "migrateGhosttyTheme", keywords: ["ghostty", "import"]) { model.migrateGhosttyTheme() },
            BuiltInSpec("square.and.arrow.down", "Import Theme File…", "", pinKey: "importThemeFile", shortcutID: "importThemeFile") { model.showSettings = true; model.importThemeFile = true },
            BuiltInSpec("sparkles.rectangle.stack", "Change Interface Style", "", pinKey: "subpage.interfaceStyle", staysOpen: true) { model.openPaletteSubpage(.interfaceStyle) },
            toggle(model.interfaceAppearance.tintWithTheme, "Tint with theme", "Tint with theme", "toggleTintWithTheme", "paintbrush") { var next = model.interfaceAppearance; next.tintWithTheme.toggle(); model.interfaceAppearance = next },
            choice("Change Terminal Font", "terminalFont", "textformat"),
            choice("Change Terminal Font Size", "fontSize", "textformat.size"),
            choice("Change Terminal Padding Color", "paddingColor", "square.dashed"),
            choice("Selection Foreground", "selectionForeground", "character.textbox"),
            choice("Selection Background", "selectionBackground", "highlighter"),
            choice("Set copy on selection", "copyOnSelection", "doc.on.clipboard"),
            toggle(model.selectionPreferences.roundedCorners, "Enable Rounded Selection Corners", "Disable Rounded Selection Corners", "toggleRoundedSelection") { model.selectionPreferences.roundedCorners.toggle() },
            toggle(model.typography.fontSmoothing, "Enable Terminal Font Smoothing", "Disable Terminal Font Smoothing", "toggleFontSmoothing") { model.typography.fontSmoothing.toggle() },
            toggle(model.typography.ligatures, "Enable Terminal Font Ligatures", "Disable Terminal Font Ligatures", "toggleLigatures") { model.typography.ligatures.toggle() },
            choice("Change Bold and Italic Style", "boldItalic", "bold.italic.underline"),
            toggle(model.terminalColors.useDisplayP3, "Enable Display P3 Color Space", "Disable Display P3 Color Space", "toggleDisplayP3") { model.terminalColors.useDisplayP3.toggle() },
            BuiltInSpec("character.cursor.ibeam", "Change Cursor Style", "", pinKey: "subpage.cursorStyle", staysOpen: true) { model.openPaletteSubpage(.cursorStyle) },
            BuiltInSpec("option", "Change Option Key Behavior", "", pinKey: "subpage.optionKey", staysOpen: true) { model.openPaletteSubpage(.optionKey) },
            toggle(model.terminalBehavior.cursor.forceStyle, "Enable Force Cursor Style", "Disable Force Cursor Style", "toggleForceCursor") { model.terminalBehavior.cursor.forceStyle.toggle() },
            choice("Change Cursor Blink Interval", "blinkInterval", "cursorarrow.rays"),
            toggle(model.cursorShadersEnabled, "Enable Cursor Shaders", "Disable Cursor Shaders", "toggleCursorShaders", "sparkles") { model.cursorShadersEnabled.toggle() },
            choice("Change Cursor Shader", "cursorShader", "sparkles"),
            BuiltInSpec("rectangle.inset.filled", "Comfortable Pane Style", "", pinKey: "paneStyle.comfortable") { model.paneStyle = .comfortable },
            BuiltInSpec("rectangle.inset.filled", "Compact Pane Style", "", pinKey: "paneStyle.compact") { model.paneStyle = .compact },
            toggle(model.autobalanceSplits, "Enable Autobalance Splits", "Disable Autobalance Splits", "autobalanceSplits", "slider.horizontal.3") { model.autobalanceSplits.toggle() },
            toggle(model.paneBehavior.focusFollowsMouse, "Enable Focus Follows Mouse", "Disable Focus Follows Mouse", "toggleFocusFollowsMouse", "cursorarrow.motionlines") { var next = model.paneBehavior; next.focusFollowsMouse.toggle(); model.paneBehavior = next },
            toggle(model.paneBehavior.highlightActivePane, "Show Border on Active Pane", "Hide Border on Active Pane", "toggleActiveBorder", "square.dashed") { var next = model.paneBehavior; next.highlightActivePane.toggle(); model.paneBehavior = next },
            BuiltInSpec("rectangle.topthird.inset.filled", "Tabs Above", "", pinKey: "tabStyle.above") { model.tabStyle = .above },
            BuiltInSpec("sidebar.left", "Tabs on Left Side", "", pinKey: "tabStyle.left") { model.tabStyle = .left },
            BuiltInSpec("sidebar.right", "Tabs on Right Side", "", pinKey: "tabStyle.right") { model.tabStyle = .right },
            toggle(model.effectiveTextContrast, "Enable Text Contrast Correction", "Disable Text Contrast Correction", "toggleTextContrast") { model.improveTextContrast = !model.effectiveTextContrast },
            toggle(model.showsPaneHeaders, "Show Pane Headers", "Hide Pane Headers", "toggleSplitHeaders", "menubar.rectangle") { model.showsPaneHeaders.toggle() },
            choice("Change Tab Icon Count", "tabIconCount", "square.stack"),
            choice("Change Tab Icon Color", "tabIconColor", "paintpalette"),
            choice("Change Shell Icon Theme", "shellIconTheme", "terminal"),
            toggle(model.preservesWindowWidthOnSidebarToggle, "Enable Preserve Width When Resizing Sidebar", "Disable Preserve Width When Resizing Sidebar", "togglePreserveWidth") { model.preservesWindowWidthOnSidebarToggle.toggle() },
            choice("Change Sidebar Text Size", "sidebarTextSize", "textformat.size"),
            choice("Change Sidebar Swipe Gesture", "sidebarSwipe", "hand.draw"),
            toggle(model.localPreferences.usesTrackpadGestures, "Enable Trackpad Gestures", "Disable Trackpad Gestures", "toggleTrackpadGestures") { model.localPreferences.usesTrackpadGestures.toggle() },
            choice("Change Animation Style", "animationStyle", "wind"),
            choice("Change App Icon", "appIcon", "app"),
            choice("Change App Icon Visibility", "appIconVisibility", "dock.rectangle"),
            // Keep this row in sync with Settings › Interface › Language.
            choice("Change Language", "language", "globe"),
            toggle(model.showWindowOnLaunch, "Enable Show Window on Launch", "Disable Show Window on Launch", "toggleShowWindowOnLaunch") { model.showWindowOnLaunch.toggle() },
            toggle(model.keepRunningAfterLastWindowClosed, "Enable Keep Running After Last Window Closes", "Disable Keep Running After Last Window Closes", "toggleKeepRunningAfterLastWindowClosed") { model.keepRunningAfterLastWindowClosed.toggle() },
            toggle(model.localPreferences.matchProgramBackgrounds, "Enable Match Program Backgrounds", "Disable Match Program Backgrounds", "toggleMatchBackgrounds") { model.localPreferences.matchProgramBackgrounds.toggle() },
            choice("Change Inactive Pane Fade", "inactiveFade", "circle.dotted"),
            toggle(model.fadeInactiveWindows, "Enable Fade Panes for Inactive Windows", "Disable Fade Panes for Inactive Windows", "toggleFadeInactiveWindows") { model.setFadeInactiveWindows(!model.fadeInactiveWindows) },
            choice("Change Light Theme", "lightTheme", "sun.max"),
            choice("Change Dark Theme", "darkTheme", "moon"),
            toggle(model.themeSelection.lightExtendedPalette, "Enable Extended Light Theme Palette", "Disable Extended Light Theme Palette", "toggleLightExtended") { var next = model.themeSelection; next.lightExtendedPalette.toggle(); model.themeSelection = next },
            toggle(model.themeSelection.darkExtendedPalette, "Enable Extended Dark Theme Palette", "Disable Extended Dark Theme Palette", "toggleDarkExtended") { var next = model.themeSelection; next.darkExtendedPalette.toggle(); model.themeSelection = next },
            choice("Change Terminal Font Style", "fontStyle", "textformat.alt"),
            choice("Change Character Spacing", "characterSpacing", "character"),
            choice("Change Line Height", "lineHeight", "arrow.up.and.down.text.horizontal"),
            choice("Change Horizontal Padding", "horizontalPadding", "arrow.left.and.right"),
            choice("Change Vertical Padding", "verticalPadding", "arrow.up.and.down"),
            toggle(model.terminalColors.forceThemePalette, "Enable Force Theme Palette for Text", "Disable Force Theme Palette for Text", "toggleForcePalette") { model.terminalColors.forceThemePalette.toggle() },
            toggle(model.terminalInput.showKeySequenceHints, "Show Key Sequence Hints", "Hide Key Sequence Hints", "toggleKeyHints") { model.terminalInput.showKeySequenceHints.toggle() },
            toggle(model.terminalInput.smoothScrolling, "Enable Smooth Scrolling", "Disable Smooth Scrolling", "toggleSmoothScrolling") { model.terminalInput.smoothScrolling.toggle() },
            toggle(model.smoothTerminalResizing, "Enable Smooth Terminal Resizing", "Disable Smooth Terminal Resizing", "toggleSmoothResizing") { model.smoothTerminalResizing.toggle() },
            toggle(model.selectionPreferences.playAnimationOnCopy, "Enable Animation on Copy", "Disable Animation on Copy", "toggleCopyAnimation") { model.selectionPreferences.playAnimationOnCopy.toggle() },
            choice("Change Links That Open Apps", "links", "link"),
            toggle(model.localPreferences.showRecentPaths, "Show Recently Used Paths", "Hide Recently Used Paths", "toggleRecentPaths") { model.localPreferences.showRecentPaths.toggle() },
            toggle(model.terminalSession.preferGeneratedTitles, "Enable Prefer Generated Titles", "Disable Prefer Generated Titles", "toggleGeneratedTitles") { model.terminalSession.preferGeneratedTitles.toggle() },
            toggle(model.restoresSessionsOnLaunch, "Enable Restore Sessions on Launch", "Disable Restore Sessions on Launch", "toggleRestoreSessions") { model.restoresSessionsOnLaunch.toggle() },
            choice("Change Notification Position", "notificationPosition", "bell"),
            toggle(model.notifications.showActivityInTabs, "Show Activity in Tabs", "Hide Activity in Tabs", "toggleActivityInTabs") { model.notifications.showActivityInTabs.toggle() },
            toggle(model.notifications.showSystemNotifications, "Show System Notifications", "Hide System Notifications", "toggleSystemNotifications") { model.notifications.showSystemNotifications.toggle() },
            toggle(model.notifications.badgeDockIcon, "Enable Dock Icon Badge", "Disable Dock Icon Badge", "toggleDockBadge") { model.notifications.badgeDockIcon.toggle() },
            toggle(model.notifications.playSounds, "Enable Activity Sounds", "Disable Activity Sounds", "toggleActivitySounds") { model.notifications.playSounds.toggle() },
            toggle(model.notifications.includeIdleProcesses, "Include Idle Processes in Activity", "Exclude Idle Processes from Activity", "toggleIdleProcesses") { model.notifications.includeIdleProcesses.toggle() },
            toggle(model.notifications.showProcessesInActivity, "Show Each Process in Tabs", "Hide Each Process in Tabs", "toggleProcessesInTabs") { model.notifications.showProcessesInActivity.toggle() },
            BuiltInSpec("ellipsis", "Change Working Status", "", pinKey: "status.working", staysOpen: true) { model.openPaletteSubpage(.activityStatus(.working)) },
            BuiltInSpec("nosign", "Change Blocked Status", "", pinKey: "status.blocked", staysOpen: true) { model.openPaletteSubpage(.activityStatus(.blocked)) },
            BuiltInSpec("exclamationmark.triangle", "Change Error Status", "", pinKey: "status.error", staysOpen: true) { model.openPaletteSubpage(.activityStatus(.error)) },
            BuiltInSpec("checkmark", "Change Done Status", "", pinKey: "status.done", staysOpen: true) { model.openPaletteSubpage(.activityStatus(.done)) },
            toggle(model.notifications.terminalNotifications, "Enable Terminal Notifications", "Disable Terminal Notifications", "toggleTerminalNotifications") { model.notifications.terminalNotifications.toggle() },
            BuiltInSpec("sidebar.right", model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar", "⌘/", pinKey: "toggleSidebar", shortcutID: "toggleSidebar") { model.toggleSidebar() },
            BuiltInSpec("eye", model.showActivity ? "Hide Activity" : "Show Activity", "⌘.", pinKey: "activity", shortcutID: "activity") { model.toggleActivity() },
            BuiltInSpec("rectangle.stack", "Show Activity by Session", "", pinKey: "showActivityBySession", shortcutID: "showActivityBySession") { model.showSidebarActivity(grouping: .session) },
            BuiltInSpec("list.number", "Show Activity by Priority", "", pinKey: "showActivityByPriority", shortcutID: "showActivityByPriority") { model.showSidebarActivity(grouping: .priority) },
            BuiltInSpec("line.3.horizontal.decrease.circle", "Focus Tab Filter", "", pinKey: "filterSidebar", shortcutID: "focusTabFilter") { model.focusSidebarFilter() },
            BuiltInSpec("circle.lefthalf.filled", "Auto Color Scheme", "", pinKey: "colorScheme.auto") { model.colorScheme = .auto },
            BuiltInSpec("sun.max", "Light Color Scheme", "", pinKey: "colorScheme.light") { model.colorScheme = .light },
            BuiltInSpec("moon", "Dark Color Scheme", "", pinKey: "colorScheme.dark") { model.colorScheme = .dark },
            BuiltInSpec("gearshape", "Settings…", "⌘,", pinKey: "settings", shortcutID: "settings") {
                if !NSApp.sendAction(#selector(AppDelegate.settings(_:)), to: nil, from: nil) {
                    model.showSettings = true
                }
            },
            BuiltInSpec("arrow.down.circle", FugueAppUpdater.shared.phase.isReadyToInstall ? "Restart to Update Fugue" : "Check for Updates", "", pinKey: "checkForUpdates") {
                if FugueAppUpdater.shared.phase.isReadyToInstall {
                    _ = FugueAppUpdater.shared.installUpdateNow()
                } else {
                    FugueAppUpdater.shared.checkForUpdates()
                }
            },
            // Only while the install waits for them (`InstallCatchUpController`).
            BuiltInSpec("server.rack", "Update Fugue Server…", "", pinKey: "updateServer") { send(#selector(AppDelegate.updateFugueServer(_:))) },
            BuiltInSpec("arrow.clockwise.circle", "Relaunch Updated Fugue", "", pinKey: "relaunchUpdatedFugue") { send(#selector(AppDelegate.relaunchUpdatedFugue(_:))) },
            choice("Change Automatic Updates", "updateAutomation", "arrow.triangle.2.circlepath"),
            BuiltInSpec("sparkles", "Open Onboarding Session…", "", pinKey: "openOnboarding", shortcutID: "openOnboarding") { send(#selector(AppDelegate.openOnboarding(_:))) },
            BuiltInSpec("lock.shield", "Grant System Permissions…", "", pinKey: "grantPermissions", shortcutID: "grantPermissions") { send(#selector(AppDelegate.grantPermissions(_:))) },
            BuiltInSpec("info.circle", "Copy Version Info", "", pinKey: "copyVersionInfo", shortcutID: "copyVersionInfo") { send(#selector(AppDelegate.copyVersionInfo(_:))) },
            BuiltInSpec("ladybug", "Copy Debug Info", "", pinKey: "copyDebugInfo", shortcutID: "copyDebugInfo") { send(#selector(AppDelegate.copyDebugInfo(_:))) },
            BuiltInSpec("puzzlepiece.extension", "Install Fugue for Agents", "", pinKey: "installAgents", shortcutID: "installAgents") { send(#selector(AppDelegate.installAgents(_:))) },
            BuiltInSpec("link", "Copy Web Shell URL", "", pinKey: "copyWebShellURL") {
                let bridge = model.resolvedFeishuBridge
                if let url = bridge.permanentWebShellURL {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                } else {
                    send(#selector(AppDelegate.openWebShellSettings(_:)))
                }
            },
            BuiltInSpec("link.badge.plus", "Copy Web Shell Link to Current Tab", "", pinKey: "copyWebShellTabLink") {
                let bridge = model.resolvedFeishuBridge
                if let paneID = model.focusedPane?.id, let url = bridge.permanentWebShellURL(for: paneID) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
            },
            BuiltInSpec("globe", "Open Web Shell in Browser", "", pinKey: "openWebShellInBrowser") {
                if let urlStr = model.resolvedFeishuBridge.permanentWebShellURL, let url = URL(string: urlStr) {
                    NSWorkspace.shared.open(url)
                }
            },
            BuiltInSpec("qrcode", "Web Shell Settings & QR Code…", "", pinKey: "openWebShellSettings") {
                send(#selector(AppDelegate.openWebShellSettings(_:)))
            },
            BuiltInSpec("arrow.triangle.2.circlepath", "Rotate Web Shell URL", "", pinKey: "rotateWebShellURL") {
                _ = model.resolvedFeishuBridge.rotatePermanentWebShellURL()
            },
            toggle(model.resolvedFeishuBridge.preferences.webShellEnabled, "Enable Web Shell", "Disable Web Shell", "toggleWebShell") {
                let bridge = model.resolvedFeishuBridge
                bridge.setWebShellEnabled(!bridge.preferences.webShellEnabled)
            },
            BuiltInSpec("doc.on.clipboard", "Copy Config File Path", "", pinKey: "copyConfigurationPath", shortcutID: "copyConfigurationPath") {
                if let path = controller?.configurationURL?.path { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
            },
            BuiltInSpec("arrow.clockwise", "Reload Config", "", pinKey: "reloadConfiguration", shortcutID: "reloadConfiguration") { controller?.reloadConfiguration() },
            BuiltInSpec("keyboard", "Change Shortcut…", "", pinKey: "changeShortcut", shortcutID: "changeShortcut", staysOpen: true) { model.openPaletteSubpage(.changeShortcut) }
        ].filter { spec in
            if spec.pinKey == "updateServer", !InstallCatchUpController.shared.offersServerUpdate { return false }
            if spec.pinKey == "relaunchUpdatedFugue", !InstallCatchUpController.shared.offersRelaunch { return false }
            let webShellOn = model.resolvedFeishuBridge.preferences.webShellEnabled
            if ["openWebShellInBrowser", "rotateWebShellURL"].contains(spec.pinKey), !webShellOn { return false }
            if spec.pinKey == "copyWebShellTabLink", !(webShellOn && model.focusedPane != nil) { return false }
            if ["muteTab", "closeTab", "renameTab", "moveTabTo"].contains(spec.pinKey), model.currentTab == nil { return false }
            if ["toggleSidebar", "filterSidebar", "showActivityBySession", "showActivityByPriority"].contains(spec.pinKey), !model.tabStyle.isSidebar { return false }
            if spec.pinKey == "movePaneToTab", !model.canChoosePaneTabDestination { return false }
            if spec.pinKey == "movePaneToNewTab", !model.canMovePaneToNewTab() { return false }
            if model.focusedPane == nil, ["focusPaneDirection.0", "focusPaneDirection.1", "focusPaneDirection.2", "focusPaneDirection.3", "find",
                "jumpToPreviousPrompt", "jumpToNextPrompt", "copyPaneID", "clearTerminal", "resetTerminal", "closePane", "copyFromPane", "pasteIntoPane",
                "selectAllInPane", "renamePane", "agentRelay", "newFloatingPane", "scrollFocusedPageUp", "scrollFocusedPageDown"].contains(spec.pinKey) { return false }
            if ["previousPane", "nextPane", "focusPaneDirection.0", "focusPaneDirection.1", "focusPaneDirection.2", "focusPaneDirection.3", "balanceSplits", "closePane"].contains(spec.pinKey),
               (model.currentTab?.visiblePaneIDs.count ?? 0) < 2 { return false }
            if ["splitColumns", "splitLeft"].contains(spec.pinKey), !model.canSplit(.columns, size: viewportSize) { return false }
            if ["splitRows", "splitUp"].contains(spec.pinKey), !model.canSplit(.rows, size: viewportSize) { return false }
            if spec.pinKey == "splitBestFit", model.bestFitSplitDirection(size: viewportSize) == nil { return false }
            let moves: [String: PaneDirection] = ["movePaneDirection.0": .left, "movePaneDirection.1": .right,
                "movePaneDirection.2": .up, "movePaneDirection.3": .down]
            if let direction = moves[spec.pinKey], model.paneMovementTarget(direction, size: viewportSize) == nil { return false }
            if spec.pinKey == "moveTabLeft", !model.canMoveTab(-1) { return false }
            if spec.pinKey == "moveTabRight", !model.canMoveTab(1) { return false }
            if spec.pinKey == "floatPane", !model.canToggleFloating() { return false }
            if ["minimizeFloating", "minimizeAllFloating"].contains(spec.pinKey), !model.hasFloatingLayers { return false }
            if spec.pinKey == "zoomPane", !model.canZoom() { return false }
            if ["insertPath", "goToDirectory"].contains(spec.pinKey), !model.canInsertPath { return false }
            if spec.pinKey == "moveTabToWindow", !model.canPresentTab { return false }
            if ["nextSession", "previousSession"].contains(spec.pinKey), liveSessionCount <= 1 { return false }
            if spec.pinKey == "choice.sidebarTextSize", !model.tabStyle.isSidebar { return false }
            if spec.pinKey == "collapseOtherSessions", !(model.tabStyle.isSidebar && model.sidebarVisible && !model.isSidebarFiltering && model.sessionStore.hasOtherExpandedSessions(excluding: model.controlID)) { return false }
            if ["copyConfigurationPath", "reloadConfiguration"].contains(spec.pinKey), controller?.configurationURL == nil { return false }
            if spec.pinKey == "migrateGhosttyTheme" {
                if !ghosttyEligibility.valid {
                    ghosttyEligibility.value = model.canMigrateGhosttyTheme
                    ghosttyEligibility.valid = true
                }
                if !ghosttyEligibility.value { return false }
            }
            // Build 1853 hides tab cycling with a single tab and lists every mode, checking the current one.
            if ["nextTab", "previousTab", "closeOtherTabs"].contains(spec.pinKey), model.tabs.count <= 1 { return false }
            if spec.pinKey == "closeOtherPanes", (model.currentTab?.paneIDs.count ?? 0) <= 1 { return false }
            guard !model.paletteQuery.isEmpty else { return true }
            return PaletteSearch.score(title: L(spec.title), keywords: PaletteSearch.localizedKeywords(spec.title, spec.keywords + PaletteKeywords.forPin(spec.pinKey)), query: model.paletteQuery) != nil
        }
        let keywordsByPin = Dictionary(specs.map { ($0.pinKey, PaletteSearch.localizedKeywords($0.title, $0.keywords + PaletteKeywords.forPin($0.pinKey))) }, uniquingKeysWith: { first, _ in first })
        let sectionByPin = Dictionary(specs.compactMap { spec in spec.section.map { (spec.pinKey, $0) } }, uniquingKeysWith: { first, _ in first })

        var sectionSeen = Set<String>()
        let native = specs.map { spec -> Action in
            let header = spec.section.flatMap { model.paletteQuery.isEmpty && sectionSeen.insert($0).inserted ? $0 : nil }
            let shortcut: String
            if let controller, let id = spec.shortcutID, controller.actions.contains(where: { $0.id == id }) {
                shortcut = controller.sequence(for: id).map(\.label).joined(separator: " ")
            } else {
                shortcut = spec.fallbackShortcut
            }
            let current = ["paneStyle." + model.paneStyle.rawValue, "tabStyle." + model.tabStyle.rawValue, "colorScheme." + model.colorScheme.rawValue]
            let value = shortcut.isEmpty ? model.paletteMainListValue(spec.pinKey) : nil
            let verbatimValue = value != nil && ["choice.terminalFont", "choice.lightTheme", "choice.darkTheme"].contains(spec.pinKey)
            return Action(
                (spec.symbol, spec.title, value ?? shortcut, spec.action),
                sectionTitle: header,
                pinKey: spec.pinKey,
                shortcutActionID: spec.shortcutID,
                staysOpen: spec.staysOpen,
                checked: current.contains(spec.pinKey),
                verbatimDetail: verbatimValue
            )
        }
        let configured = (controller?.paletteActions(matching: model.paletteQuery) ?? []).map { action in
            Action(("bolt", action.title, action.shortcut, { [weak controller, weak model] in
                guard let model, !model.isClosed, !model.settingsBlocksInput, model.error == nil,
                      NSApp.isActive, model.window?.isKeyWindow == true, model.window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
                _ = controller?.performPaletteAction(action.id, revision: action.revision)
            }), id: action.id, subtitle: action.description, pinKey: action.id, shortcutActionID: action.id,
                   verbatimTitle: true, verbatimSubtitle: true, verbatimDetail: true)
        }

        let allCommands = native + configured
        let orderedCommands: [Action]
        if model.paletteQuery.isEmpty, !model.pinnedPaletteCommandIDs.isEmpty {
            let byPin = Dictionary(uniqueKeysWithValues: allCommands.compactMap { action in
                action.pinKey.map { ($0, action) }
            })
            let pinned = model.pinnedPaletteCommandIDs.enumerated().compactMap { offset, key -> Action? in
                guard let item = byPin[key] else { return nil }
                return Action(item.command, id: "pinned-\(item.id)", subtitle: item.subtitle,
                              sectionTitle: offset == 0 ? "Pinned" : nil,
                              pinKey: item.pinKey, shortcutActionID: item.shortcutActionID, staysOpen: item.staysOpen, checked: item.checked,
                              verbatimTitle: item.verbatimTitle, verbatimSubtitle: item.verbatimSubtitle, verbatimDetail: item.verbatimDetail)
            }
            let pinnedSet = Set(model.pinnedPaletteCommandIDs)
            let rest = allCommands.filter { item in item.pinKey.map { !pinnedSet.contains($0) } ?? true }
            if !pinned.isEmpty {
                let taggedRest = rest.enumerated().map { offset, item in
                    Action(item.command, id: item.id, subtitle: item.subtitle,
                           sectionTitle: offset == 0 ? "Commands" : nil,
                           pinKey: item.pinKey, shortcutActionID: item.shortcutActionID, staysOpen: item.staysOpen, checked: item.checked,
                           verbatimTitle: item.verbatimTitle, verbatimSubtitle: item.verbatimSubtitle, verbatimDetail: item.verbatimDetail)
                }
                orderedCommands = pinned + taggedRest
            } else {
                orderedCommands = allCommands
            }
        } else if model.paletteQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            orderedCommands = allCommands
        } else {
            // Build 1853 ranks search results (see `PaletteSearch`) and groups them by section ("Pane",
            // otherwise "Commands"); the group holding the best match comes first.
            let ranked = PaletteSearch.ranked(allCommands, title: { $0.verbatimTitle ? $0.command.1 : L($0.command.1) },
                                              keywords: { $0.pinKey.flatMap { keywordsByPin[$0] } ?? [] }, query: model.paletteQuery)
            let section: (Action) -> String = { $0.pinKey.flatMap { sectionByPin[$0] } ?? "Commands" }
            var groups: [(title: String, items: [Action])] = []
            for item in ranked {
                if let index = groups.firstIndex(where: { $0.title == section(item) }) { groups[index].items.append(item) }
                else { groups.append((section(item), [item])) }
            }
            orderedCommands = groups.flatMap { group in
                group.items.enumerated().map { offset, item in
                    var row = Action(item.command, id: item.id, subtitle: item.subtitle, sectionTitle: offset == 0 ? group.title : nil,
                                     pinKey: item.pinKey, shortcutActionID: item.shortcutActionID, staysOpen: item.staysOpen, checked: item.checked,
                                     verbatimTitle: item.verbatimTitle, verbatimSubtitle: item.verbatimSubtitle, verbatimDetail: item.verbatimDetail)
                    row.icon = item.icon; row.completion = item.completion; row.chevron = item.chevron
                    return row
                }
            }
        }

        let trimmedQuery = model.paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return orderedCommands }
        let openSessions = WorkspaceSessionDirectory.openWorkspaces(including: model)
        let sessionMatches = openSessions.compactMap { session -> Action? in
            guard session.workspaceName.localizedCaseInsensitiveContains(trimmedQuery) else { return nil }
            let isCurrent = session.controlID == model.controlID
            return Action(
                (isCurrent ? "checkmark.circle.fill" : "rectangle.stack", session.workspaceName, isCurrent ? "Current Session" : "Switch Session", {
                    model.selectSession(session.controlID)
                }),
                id: "switch-session-\(session.controlID.uuidString)",
                subtitle: "\(session.tabs.count) tab\(session.tabs.count == 1 ? "" : "s")",
                verbatimTitle: true
            )
        }
        let taggedSessions = sessionMatches.enumerated().map { offset, item in
            Action(item.command, id: item.id, subtitle: item.subtitle, sectionTitle: offset == 0 ? "Sessions" : nil,
                   verbatimTitle: item.verbatimTitle, verbatimSubtitle: item.verbatimSubtitle, verbatimDetail: item.verbatimDetail)
        }
        var tabMatches: [Action] = []
        for session in openSessions {
            let isCurrentSession = session.controlID == model.controlID
            for (index, tab) in session.tabs.enumerated() {
                let pane = session.panes[tab.focused]
                let title = tab.label ?? pane?.title ?? "Terminal"
                let path = pane?.displayPath ?? ""
                let matches = title.localizedCaseInsensitiveContains(trimmedQuery) ||
                    path.localizedCaseInsensitiveContains(trimmedQuery)
                guard matches else { continue }
                let shortcutHint = isCurrentSession
                    ? (TabShortcutHintMonitor.shortcutNumber(for: index, total: session.tabs.count).map { "⌘\($0)" } ?? "Switch Tab")
                    : session.workspaceName
                let subtitleParts = [openSessions.count > 1 ? session.workspaceName : nil, path.isEmpty ? nil : path].compactMap { $0 }
                tabMatches.append(Action(
                    ("terminal", title, shortcutHint, {
                        model.selectTabInSession(sessionID: session.controlID, tabID: tab.id)
                    }),
                    id: "switch-tab-\(tab.id.uuidString)",
                    subtitle: subtitleParts.isEmpty ? nil : subtitleParts.joined(separator: " · "),
                    verbatimTitle: true,
                    verbatimSubtitle: true,
                    verbatimDetail: !isCurrentSession
                ))
            }
        }
        let taggedTabs = tabMatches.enumerated().map { offset, item in
            Action(item.command, id: item.id, subtitle: item.subtitle, sectionTitle: offset == 0 ? "Tabs" : nil,
                   verbatimTitle: item.verbatimTitle, verbatimSubtitle: item.verbatimSubtitle, verbatimDetail: item.verbatimDetail)
        }
        return orderedCommands + taggedSessions + taggedTabs
    }

    /// Pages tag every row with its section; the list shows each header once, above the first row.
    private static func headingSectionsOnce(_ rows: [Action]) -> [Action] {
        var previous: String?
        return rows.map { row in
            guard let section = row.sectionTitle else { previous = nil; return row }
            defer { previous = section }
            guard section == previous else { return row }
            var plain = Action(row.command, id: row.id, subtitle: row.subtitle, sectionTitle: nil, pinKey: row.pinKey,
                               shortcutActionID: row.shortcutActionID, staysOpen: row.staysOpen, checked: row.checked,
                               verbatimTitle: row.verbatimTitle, verbatimSubtitle: row.verbatimSubtitle, verbatimDetail: row.verbatimDetail)
            plain.icon = row.icon; plain.completion = row.completion; plain.chevron = row.chevron
            return plain
        }
    }

    private static func rowScrollID(_ id: String) -> String { "row\u{1}" + id }
    private static func sectionScrollID(_ id: String) -> String { "section\u{1}" + id }
    private static func identity(_ actions: [Action]) -> [String] {
        actions.map { [$0.id, $0.command.1, $0.command.2, $0.subtitle ?? "", $0.sectionTitle ?? ""].joined(separator: "\0") }
    }

    var body: some View {
        let theme = TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance)
        let actions = model.showPalette ? availableActions : closingActions
        let selectedIndex = model.paletteSelection.validIndex(count: actions.count)
        let identity = model.showPalette ? Self.identity(actions) : []

        Group {
            if let recordingTitle = model.paletteRecordingActionTitle {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Type a new keybinding for “\(recordingTitle)” — press Esc to cancel.")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondary)
                    Spacer()
                }
                .padding(.horizontal, 19)
                .padding(.bottom, 12)
            }
            resultsList(actions, selectedIndex: selectedIndex, theme: theme)
            if showsPaletteFooter {
                Divider().opacity(0.6)
                paletteFooter(theme: theme)
            }
        }
        .onAppear {
            wireFieldHandlers()
            if model.showPalette {
                if model.paletteSubpage != nil, let index = actions.firstIndex(where: \.checked) {
                    model.paletteSelection.select(index)
                }
                syncVisibleContent(actions)
            }
        }
        .onChange(of: model.showPalette) { _, shown in
            if shown {
                wireFieldHandlers()
                if model.paletteSubpage != nil, let index = actions.firstIndex(where: \.checked) {
                    model.paletteSelection.select(index)
                }
                syncVisibleContent(actions)
            } else {
                ghosttyEligibility.valid = false
                hoveredActionID = nil
            }
        }
        .onChange(of: actions.map(\.id)) { _, commands in
            if model.showPalette, model.paletteSelection.index >= commands.count {
                model.paletteSelection.reset()
            }
        }
        // Build 1853 opens a page on its current value.
        .onChange(of: model.paletteSubpage) { _, page in
            guard model.showPalette, page != nil, let index = availableActions.firstIndex(where: \.checked) else { return }
            model.paletteSelection.select(index)
        }
        .onChange(of: identity) { _, _ in
            if model.showPalette {
                wireFieldHandlers()
                syncVisibleContent(actions)
            }
        }
        .onChange(of: livePlaceholder() + liveEmptyMessage) { _, _ in
            if model.showPalette {
                closingPlaceholder = livePlaceholder()
                closingEmptyMessage = liveEmptyMessage
            }
        }
        .onDisappear {
            ghosttyEligibility.valid = false
            closingActions = []
            hoveredActionID = nil
            handlers.clear()
        }
    }

    private func wireFieldHandlers() {
        // Keys can arrive before the list re-renders after typing, so read the live list on demand.
        handlers.move = { delta in
            hoverLocation = NSEvent.mouseLocation
            let live = model.showPalette ? availableActions : closingActions
            model.paletteSelection.move(delta, count: live.count)
        }
        handlers.submit = {
            let live = model.showPalette ? availableActions : closingActions
            if let index = model.paletteSelection.validIndex(count: live.count) {
                let item = live[index]
                run(item.command.3, staysOpen: item.staysOpen)
            }
        }
        handlers.alternate = {
            let live = model.showPalette ? availableActions : closingActions
            guard let index = model.paletteSelection.validIndex(count: live.count),
                  let id = live[index].shortcutActionID,
                  controller?.canRecord(id) == true else { return }
            model.beginPaletteShortcutRecording(actionID: id, title: live[index].command.1)
        }
        handlers.complete = {
            let live = model.showPalette ? availableActions : closingActions
            guard let index = model.paletteSelection.validIndex(count: live.count),
                  let completion = live[index].completion else { return false }
            model.completePaletteQuery(completion)
            return true
        }
    }

    private func syncVisibleContent(_ actions: [Action]? = nil) {
        let resolved = actions ?? availableActions
        closingActions = resolved
        closingPlaceholder = livePlaceholder()
        closingEmptyMessage = liveEmptyMessage
        if model.showPalette {
            model.paletteRenderedRows = resolved.map(\.command.1)
            model.paletteRenderedDetails = resolved.map { [$0.command.2, $0.sectionTitle ?? ""] }
        }
    }

    /// Build 1758: "Change Keybinding ⌘↩   Action ↩".
    private func paletteFooter(theme: TerminalTheme) -> some View {
        func keycap(_ text: String) -> some View {
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(theme.secondary)
                .padding(.horizontal, 5).frame(minWidth: 22, minHeight: 18)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.secondary.opacity(0.35), lineWidth: 0.75))
        }
        return HStack(spacing: 6) {
            Spacer()
            Text("Change Keybinding").foregroundStyle(theme.secondary)
            keycap("⌘↩")
            Text("Action").foregroundStyle(theme.secondary).padding(.leading, 8)
            keycap("↩")
        }.font(.system(size: 11)).padding(.horizontal, 12).frame(height: 34)
            .accessibilityElement(children: .combine).accessibilityLabel("Change Keybinding ⌘↩, Action ↩")
    }

    private func resultsList(_ actions: [Action], selectedIndex: Int?, theme: TerminalTheme) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                rowsStack(actions.count) {
                    ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                        if let sectionTitle = action.sectionTitle {
                            Text(L(sectionTitle))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(theme.tertiary)
                                .padding(.horizontal, 12)
                                .padding(.top, index == 0 ? 2 : 8)
                                .padding(.bottom, 2)
                                .allowsHitTesting(false)
                                .id(Self.sectionScrollID(action.id))
                        }
                        let selected = selectedIndex == index
                        HStack(spacing: 0) {
                            Button { run(action.command.3, staysOpen: action.staysOpen) } label: {
                                actionLabel(action, selected: selected, theme: theme)
                            }.buttonStyle(.plain)
                        }
                        .id(Self.rowScrollID(action.id))
                        .onHover { hovering in
                            guard model.showPalette else { hoveredActionID = nil; return }
                            if hovering { hoveredActionID = action.id }
                            else if hoveredActionID == action.id { hoveredActionID = nil }
                            // Scrolling under a stationary pointer must not override keyboard selection.
                            guard hovering, hoverLocation != NSEvent.mouseLocation,
                                  actions.indices.contains(index), actions[index].id == action.id else { return }
                            hoverLocation = NSEvent.mouseLocation
                            model.paletteSelection.select(index)
                        }
                        .accessibilityValue(selected ? "Selected" : "")
                        .accessibilityIdentifier("fugue-palette-action-" + action.id)
                    }
                    if actions.isEmpty {
                        Text(L(model.showPalette ? liveEmptyMessage : closingEmptyMessage))
                            .foregroundStyle(theme.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(20)
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background {
                    GeometryReader { geometry in
                        Color.clear.onAppear { listHeight = geometry.size.height }
                            .onChange(of: geometry.size.height) { _, height in listHeight = height }
                    }
                }
            }
            .frame(height: min(listHeight, 426, max(100, (viewportSize.height > 0 ? viewportSize.height : 800) - 175)))
            .onChange(of: selectedIndex) { _, index in
                guard let index, actions.indices.contains(index) else { return }
                // A row that opens a section scrolls its title into view first, then the row
                // itself: the title alone used to satisfy the scroll, leaving the selected
                // row (Split Pane Left after Enter Full Screen) below the visible list.
                if actions[index].sectionTitle != nil { proxy.scrollTo(Self.sectionScrollID(actions[index].id)) }
                proxy.scrollTo(Self.rowScrollID(actions[index].id))
            }
            .onChange(of: model.paletteQuery) { _, _ in
                if model.paletteSubpage == .addRemoteHost, model.paletteAddHostError != nil {
                    model.paletteAddHostError = nil
                }
                if let first = actions.first {
                    proxy.scrollTo(first.sectionTitle != nil ? Self.sectionScrollID(first.id) : Self.rowScrollID(first.id), anchor: .top)
                }
            }
            .onReceive(HoverInterruptionCenter.shared.reset) {
                if hoveredActionID != nil { hoveredActionID = nil }
            }
        }
    }

    /// The rows' stack. A short list is a plain VStack: its height is exact, and the palette
    /// sizes itself to it (`listHeight`). A LazyVStack reports an estimated height for rows it
    /// has not laid out yet (a section title makes the first row taller than the rest) and did
    /// not report the corrected one, which left Go to Directory a row of blank space below its
    /// last folder. A long list fills the palette's maximum height either way, and stays lazy.
    @ViewBuilder
    private func rowsStack<Content: View>(_ count: Int, @ViewBuilder _ content: () -> Content) -> some View {
        if count <= Self.eagerRowLimit {
            VStack(alignment: .leading, spacing: 2, content: content)
        } else {
            LazyVStack(alignment: .leading, spacing: 2, content: content)
        }
    }

    /// Rows up to which the list is laid out eagerly: more than the 426 pt list shows, so a list
    /// shorter than the palette's maximum is always eager.
    static let eagerRowLimit = 40

    /// Build 1853 marks the matched text of command-list results: accent and semibold, or semibold
    /// on the selected row.
    private func highlightedTitle(_ title: String, selected: Bool, theme: TerminalTheme) -> AttributedString {
        var text = AttributedString(title)
        guard model.showPalette, model.paletteSubpage == nil, model.paletteRecordingActionID == nil, !model.paletteRenameWorkspace,
              model.paletteRenameTabID == nil, model.palettePaneTransfer == nil else { return text }
        for range in PaletteSearch.highlights(title: title, query: model.paletteQuery) {
            guard let lower = AttributedString.Index(range.lowerBound, within: text),
                  let upper = AttributedString.Index(range.upperBound, within: text) else { continue }
            text[lower..<upper].font = .system(size: 13, weight: .semibold)
            if !selected { text[lower..<upper].foregroundColor = theme.accentSolid }
        }
        return text
    }

    private func actionLabel(_ action: Action, selected: Bool, theme: TerminalTheme) -> some View {
        HStack(spacing: 8) {
            if let icon = action.icon {
                Image(nsImage: icon)
                    .renderingMode(icon.isTemplate ? .template : .original)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(selected ? theme.accentOnSolid : theme.foreground)
                    .frame(width: 16, height: 16)
            }
            let renderedTitle = action.verbatimTitle ? action.command.1 : L(action.command.1)
            let renderedDetail = action.verbatimDetail ? action.command.2 : L(action.command.2)
            VStack(alignment: .leading, spacing: 2) {
                Text(highlightedTitle(renderedTitle, selected: selected, theme: theme)).lineLimit(1).truncationMode(.tail).foregroundStyle(selected ? theme.accentOnSolid : theme.foreground)
                if let description = action.subtitle, !description.isEmpty {
                    Text(verbatim: action.verbatimSubtitle ? description : L(description)).font(.caption).lineLimit(2).foregroundStyle(selected ? theme.accentOnSolid.opacity(0.8) : theme.secondary)
                }
            }
            Spacer(minLength: 6)
            Text(verbatim: renderedDetail).font(.system(size: 12)).foregroundStyle(selected ? theme.accentOnSolid.opacity(0.85) : theme.tertiary)
            if action.checked {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected ? theme.accentOnSolid : theme.foreground.opacity(0.85))
                    .accessibilityLabel("Current")
            }
            if action.chevron ?? (action.staysOpen || action.command.1 == "Change Session…") {
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected ? theme.accentOnSolid : theme.secondary)
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 10).frame(minHeight: 28).contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? theme.accentSolid : .clear))
    }

    private func run(_ action: @escaping () -> Void, staysOpen: Bool = false) {
        guard model.showPalette, !model.isClosed else { return }
        // Keep the dismissed result list stable while its opacity animates.
        // Executing a structural action can immediately invalidate availability.
        syncVisibleContent()
        if model.paletteRenameTabID != nil || model.paletteRenameWorkspace || model.palettePaneTransfer != nil || staysOpen {
            action()
            return
        }
        let tab = model.selectedTab
        let pane = model.focusedPane?.id
        model.showPalette = false
        DispatchQueue.main.async {
            guard !model.isClosed, model.selectedTab == tab, model.focusedPane?.id == pane else { return }
            action()
        }
    }
}
