import FugueServerSettingsKit
import FugueSettingsUI
import SwiftUI

// MARK: - Provider Visual Identity

public enum DeckProviderStyle {
    public static func tint(for agent: DeckAgentPreset, palette: DeckPalette) -> Color {
        switch agent {
        case .codex:
            return palette.isDark
                ? Color(red: 0.19, green: 0.78, blue: 0.59)
                : Color(red: 0.08, green: 0.56, blue: 0.41)
        case .trae:
            return palette.isDark
                ? Color(red: 0.38, green: 0.64, blue: 1.00)
                : Color(red: 0.14, green: 0.44, blue: 0.90)
        case .claude:
            return palette.isDark
                ? Color(red: 0.91, green: 0.56, blue: 0.34)
                : Color(red: 0.78, green: 0.36, blue: 0.14)
        case .agy:
            return palette.isDark
                ? Color(red: 0.70, green: 0.52, blue: 0.98)
                : Color(red: 0.49, green: 0.28, blue: 0.84)
        case .cursor:
            return palette.isDark
                ? Color(red: 0.80, green: 0.80, blue: 0.76)
                : Color(red: 0.28, green: 0.28, blue: 0.25)
        }
    }
}

public struct DeckProviderIcon: View {
    let agent: DeckAgentPreset
    let palette: DeckPalette
    var size: CGFloat = 15

    public init(agent: DeckAgentPreset, palette: DeckPalette, size: CGFloat = 15) {
        self.agent = agent
        self.palette = palette
        self.size = size
    }

    public var body: some View {
        DeckAgentIconView(
            preset: agent,
            style: size >= 20 ? .tile : .glyph,
            size: size,
            palette: palette
        )
    }
}

// MARK: - T3 Code Rising Effort Bar Glyph (`EffortGlyph.tsx` parity)

public struct DeckEffortGlyph: View {
    let effort: String
    let supported: [DeckReasoningEffortOption]
    let palette: DeckPalette
    var showWordLabel: Bool = true

    private static let namedSpecial: Set<String> = ["max", "ultra", "ultracode"]
    private static let offLevels: Set<String> = ["off", "none"]

    private var resolution: (totalBars: Int, filledBars: Int, specialWord: String?, wordLabel: String) {
        let lowCur = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let opt = supported.first(where: { $0.effort.lowercased() == lowCur })
        let word = opt?.shortLabel ?? DeckReasoningEffortOption(effort: effort).shortLabel

        if Self.namedSpecial.contains(lowCur) {
            return (0, 0, word, word)
        }

        let ordinary = supported.filter { !Self.namedSpecial.contains($0.effort.lowercased()) }
        guard ordinary.count >= 2 && ordinary.count <= 6 else {
            return (3, 2, nil, word)
        }
        let startsAtOff = ordinary.first.map { Self.offLevels.contains($0.effort.lowercased()) } ?? false
        let count = startsAtOff ? ordinary.count - 1 : ordinary.count
        guard let idx = ordinary.firstIndex(where: { $0.effort.lowercased() == lowCur }) else {
            return (count, min(count, 1), nil, word)
        }
        let filled = startsAtOff ? idx : (idx + 1)
        return (count, max(0, min(count, filled)), nil, word)
    }

    public var body: some View {
        let res = resolution
        HStack(spacing: 4) {
            if let special = res.specialWord {
                Text(special)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
            } else {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(0..<res.totalBars, id: \.self) { index in
                        let maxH: CGFloat = 10
                        let minH: CGFloat = 4
                        let step = res.totalBars > 1 ? (maxH - minH) / CGFloat(res.totalBars - 1) : 0
                        let barH = round(minH + CGFloat(index) * step)
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(index < res.filledBars ? palette.fgSecondary : palette.fgTertiary.opacity(0.35))
                            .frame(width: 2, height: barH)
                    }
                }
                .frame(height: 11, alignment: .bottom)

                if showWordLabel {
                    Text(res.wordLabel)
                        .font(.system(size: 10.8, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                }
            }
        }
    }
}

// MARK: - Single Unified Model + Agent Trigger (Composer Footer)

public struct DeckModelPickerTrigger: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    /// Fits the room it is given: without the effort, its names cut. Otherwise it is as wide as
    /// what it shows.
    private let fits: Bool

    @State private var hovered = false

    public init(store: DeckStore, palette: DeckPalette) {
        self.init(store: store, palette: palette, fits: false)
    }

    init(store: DeckStore, palette: DeckPalette, fits: Bool) {
        self.store = store
        self.palette = palette
        self.fits = fits
    }

    private var triggerEffortLabel: String? {
        if store.isEffectiveComposerAntigravityOrchestrator {
            let cfg = store.effectiveAntigravityOrchestratorConfig
            let efforts = store.effectiveAntigravityOrchestratorPlannerModel?.supportedEfforts ?? []
            guard !cfg.plannerEffort.isEmpty, !efforts.isEmpty else { return nil }
            return efforts.first { $0.effort == cfg.plannerEffort }?.shortLabel
                ?? DeckReasoningEffortOption(effort: cfg.plannerEffort).shortLabel
        }
        // A model the list does not carry (one a terminal tab runs) shows the effort it runs too.
        guard let effort = store.effectiveComposerEffort,
              !store.effectiveComposerSupportedEfforts.isEmpty || store.effectiveComposerCatalogModel == nil else { return nil }
        return store.effectiveComposerSupportedEfforts.first { $0.effort == effort }?.shortLabel
            ?? DeckReasoningEffortOption(effort: effort).shortLabel
    }

    private var triggerModelTitle: String { Self.modelTitle(store) }

    /// The model the chip names: what the selected tab's agent runs, else what is picked.
    @MainActor static func modelTitle(_ store: DeckStore) -> String {
        let agent = store.effectiveComposerAgent
        if store.isEffectiveComposerAntigravityOrchestrator {
            let cfg = store.effectiveAntigravityOrchestratorConfig
            let catalog = store.catalogModels(for: .agy, isLocal: store.effectiveComposerIsLocal)
            let plannerTag = DeckModelCatalog.antigravityShortModelTag(modelID: cfg.plannerModelID, catalog: catalog)
            return "Orchestrator (\(plannerTag))"
        }
        // A registered command with no model picked starts on its own default.
        if store.composerAgentCommand != nil, store.effectiveComposerCatalogModel == nil {
            return store.effectiveComposerSelectedModelID ?? "默认模型"
        }
        // A Cursor tab's model as Cursor itself names it: the list may carry it under a shorter
        // name ("Gemini 4 Neon Extra High" for the footer's "Gemini 4 Neon 1M Extra High").
        if let shown = store.activeTerminalCursorModelName {
            return shown
        }
        if let m = store.effectiveComposerCatalogModel {
            return m.displayName
        }
        if let mid = store.effectiveComposerSelectedModelID, !mid.isEmpty {
            if agent == .claude {
                if let name = DeckModelCatalog.claudeDisplayName(forModelID: mid) { return name }
                let opt = DeckClaudeModelOption.resolve(mid)
                return opt == .default ? "Claude" : "Claude \(opt.displayName)"
            }
            return mid
        }
        if agent == .claude {
            return "Claude"
        }
        return agent.shortName
    }

    private var triggerHelpText: String {
        if store.isEffectiveComposerAntigravityOrchestrator {
            let cfg = store.effectiveAntigravityOrchestratorConfig
            let catalog = store.catalogModels(for: .agy, isLocal: store.effectiveComposerIsLocal)
            let planner = DeckModelCatalog.antigravityVariantDisplayLabel(
                modelID: cfg.plannerModelID,
                effort: cfg.plannerEffort,
                catalog: catalog
            )
            let executor = DeckModelCatalog.antigravityVariantDisplayLabel(
                modelID: cfg.executorModelID,
                effort: cfg.executorEffort,
                catalog: catalog
            )
            return "Orchestrator · Planner: \(planner) · Executor: \(executor) (⇧⌘M)"
        }
        if store.composerModelSwitchIsPending {
            return "\(store.composerModelSwitchPendingHelp) (⇧⌘M)"
        }
        if let reason = store.composerModelSwitchUnavailableReason {
            return "\(reason) (⇧⌘M)"
        }
        return "切换 Agent 与模型 · 推理深度与权限 (⇧⌘M)"
    }

    public var body: some View {
        let agent = store.effectiveComposerAgent
        let isHandoff = store.pendingAgentSwitchHandsOver
        let isOpen = store.modelPickerOpen

        Button {
            withAnimation(.easeOut(duration: 0.14)) {
                store.modelPickerOpen.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                DeckProviderIcon(agent: agent, palette: palette, size: 15)

                if let command = store.composerAgentCommand {
                    Text(command.name)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .deckCappedWidth(130)
                }

                Text(triggerModelTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isHandoff ? palette.accent : palette.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .deckCappedWidth(184)

                // The effort as a word: no bars, no disclosure arrow.
                if !fits, let label = triggerEffortLabel {
                    Text(label)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }

                // A speed other than the standard one (Codex's Fast) is in effect.
                if store.composerRunsFasterThanStandard {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.amber)
                        .accessibilityLabel("Fast")
                }

                // Picked, and typed into the agent as soon as it is idle.
                if store.composerModelSwitchIsPending {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
            }
            // t3code's composer control: 28 pt, no fill until hovered, filled while open.
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(
                        isHandoff
                            ? palette.accentSoft
                            : (isOpen ? palette.selectedBg : (hovered ? palette.hoverBg : Color.clear))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        isHandoff ? palette.accent.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: !fits, vertical: true)
        .onHover { hovered = $0 }
        .deckHelp(triggerHelpText)
    }
}

// MARK: - T3 Code 3-Column Model Picker Popover

/// The composer's model picker (t3code's): agents on the left, their models in the middle, the
/// selected model's reasoning levels on the right, and a bar across the bottom with the speed
/// (Codex's service tiers) and the permission mode. Every pick takes effect at once and the
/// picker stays open; it closes on a click outside it, Esc, its trigger or ⇧⌘M. Its size is the
/// same for every agent and model (the bottom bar is always there, its sides empty when there is
/// nothing to set), its place is fixed when it opens (`DeckRootView`), and its list keeps its
/// rows and scroll position while models are picked or starred.
public struct DeckModelPickerPopover: View {
    /// A model row's height (its star's 22 pt target with 6 pt above and below) and the gap
    /// between two rows.
    static let modelRowHeight: CGFloat = 34
    static let modelRowSpacing: CGFloat = 2
    static let width: CGFloat = 528
    static let defaultColumnsHeight: CGFloat = 320
    /// The bar under the columns: always there, whatever the agent offers.
    static let bottomBarHeight: CGFloat = 44
    /// The picker's height: the same for every agent and model.
    static var totalHeight: CGFloat { defaultColumnsHeight + bottomBarHeight }
    /// Rows a list shows before "Show more" (the CLI's hidden models are always under it).
    static let collapsedRowLimit = 8
    /// The `⌘1` badge column at the right of each row (empty past the ninth row).
    static let shortcutBadgeWidth: CGFloat = 26
    /// The id the hover gives the "Show more" row.
    static let showMoreRowID = "__show-more__"

    /// The row of `count` under `y`, measured from the top of the first row. Each row reaches
    /// half the gap towards its neighbours, so moving down the list never drops the hover.
    static func modelRowIndex(atY y: CGFloat, count: Int) -> Int? {
        let reach = modelRowSpacing / 2
        guard count > 0, y >= -reach else { return nil }
        let index = Int((y + reach) / (modelRowHeight + modelRowSpacing))
        return index < count ? index : nil
    }

    /// The rows a list shows at first, and those under "Show more": the CLI's hidden models, and
    /// past `limit` rows the rest of the others.
    static func splitForShowMore<Item>(_ items: [Item], limit: Int = collapsedRowLimit, isHidden: (Item) -> Bool) -> (shown: [Item], more: [Item]) {
        let listed = items.filter { !isHidden($0) }
        let hidden = items.filter(isHidden)
        guard listed.count > limit else { return (listed, hidden) }
        return (Array(listed.prefix(limit)), Array(listed.dropFirst(limit)) + hidden)
    }

    @Bindable var store: DeckStore
    let palette: DeckPalette

    private enum RailTab: Equatable, Hashable {
        case favorites
        case agent(DeckAgentPreset)
        /// A registered command, by its id.
        case command(String)
    }

    @State private var selectedTab: RailTab
    @State private var searchQuery: String = ""
    @State private var hoveredEffort: String?
    /// The model row under the pointer, worked out from the pointer and the rows' places in the
    /// list shown (`modelRowIndex`).
    @State private var hoveredModelID: String?
    /// "Show more" was clicked on this tab.
    @State private var showsAllRows = false
    /// The favourites an agent's tab orders its rows by, taken when the tab is shown: starring a
    /// model while the picker is open does not move rows under the pointer.
    @State private var favoritesForOrder: Set<String>
    @FocusState private var searchFocused: Bool
    /// The three columns' height; the rail scrolls when its agents need more.
    private let columnsHeight: CGFloat

    public init(store: DeckStore, palette: DeckPalette) {
        self.init(store: store, palette: palette, columnsHeight: Self.defaultColumnsHeight)
    }

    /// A shorter picker overflows the rail with fewer agents (render probes).
    init(store: DeckStore, palette: DeckPalette, columnsHeight: CGFloat) {
        self.store = store
        self.palette = palette
        self.columnsHeight = columnsHeight
        self._selectedTab = State(initialValue: Self.composerTab(store))
        self._favoritesForOrder = State(initialValue: store.favoriteModelKeys)
    }

    /// The tab of what the composer is on.
    private static func composerTab(_ store: DeckStore) -> RailTab {
        store.composerAgentCommand.map { .command($0.id) } ?? .agent(store.effectiveComposerAgent)
    }

    /// The agents of the rail. In a conversation on a registered command, the agent's usual models
    /// are not its own: the command stands in for that agent.
    private var railAgents: [DeckAgentPreset] {
        guard store.hasActiveThread, store.composerAgentCommand != nil else { return store.listedAgents }
        return store.listedAgents.filter { $0 != store.effectiveComposerAgent }
    }

    /// The command of the tab shown, by name.
    private var shownCommand: (id: String, name: String)? {
        guard case .command(let id) = selectedTab else { return nil }
        return (id, store.agentCommandRef(hostID: store.effectiveComposerHostID, id: id)?.name ?? "")
    }

    private var isSearching: Bool { !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Every model of the tab (or of every agent, for a search), in the order shown.
    private var browsedItems: [DeckStore.DeckPickerModelItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            var all: [DeckStore.DeckPickerModelItem] = []
            for agent in railAgents where store.isAgentAvailableForComposer(agent) {
                for item in store.modelsForPicker(agent: agent) {
                    if item.displayName.lowercased().contains(q)
                        || item.modelID.lowercased().contains(q)
                        || agent.shortName.lowercased().contains(q)
                        || item.subtitle.lowercased().contains(q) {
                        all.append(item)
                    }
                }
            }
            for command in store.pickerAgentCommands {
                all += store.modelsForPicker(command: command).filter { item in
                    [item.displayName, item.modelID, item.subtitle, command.display_name].contains { $0.lowercased().contains(q) }
                }
            }
            return all
        }

        switch selectedTab {
        case .favorites:
            var favs: [DeckStore.DeckPickerModelItem] = []
            for agent in railAgents where store.isAgentAvailableForComposer(agent) {
                for item in store.modelsForPicker(agent: agent) {
                    if store.isFavoriteModel(agent: agent, modelID: item.modelID) {
                        favs.append(item)
                    }
                }
            }
            return favs

        case .agent(let preset):
            let order = favoritesForOrder
            return Self.favoritesFirst(store.modelsForPicker(agent: preset)) { order.contains($0.id) }

        case .command(let id):
            return store.pickerAgentCommands.first { $0.id == id }.map(store.modelsForPicker(command:)) ?? []
        }
    }

    /// The rows the list shows, and how many more "Show more" brings in (a search shows all).
    private var listedRows: (rows: [DeckStore.DeckPickerModelItem], more: Int) {
        let items = browsedItems
        guard searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (items, 0) }
        let split = Self.splitForShowMore(items) { $0.isHidden }
        if showsAllRows { return (split.shown + split.more, 0) }
        return (split.shown, split.more.count)
    }

    /// Starred models first, each group in the agent's own order: unstarring a model puts it
    /// back where it was.
    static func favoritesFirst<Item>(_ items: [Item], isFavorite: (Item) -> Bool) -> [Item] {
        items.filter(isFavorite) + items.filter { !isFavorite($0) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                // Column 1: Left Provider Rail (`ModelPickerSidebar`)
                providerRailColumn

                // Column 2: Search + Virtual Model List (`ModelPickerContent`)
                modelListColumn
                    .overlay(alignment: .leading) {
                        Rectangle().fill(palette.border).frame(width: 1)
                    }

                // Column 3: the selected model's reasoning levels (`ComposerEffortColumn`).
                effortAndOptionsColumn
                    .overlay(alignment: .leading) {
                        Rectangle().fill(palette.border).frame(width: 1)
                    }
            }
            .frame(height: columnsHeight)

            // The bar across the bottom: speed on the left, permissions on the right. Always
            // there, so the picker keeps its height from one agent or model to the next.
            pickerBottomBar
                .frame(height: Self.bottomBarHeight)
                .overlay(alignment: .top) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }
        }
        .frame(width: Self.width)
        .background(palette.raisedBg)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.52 : 0.16), radius: 24, y: 8)
        .onAppear {
            searchFocused = true
            // The current model may be past the first rows: they open with it in view.
            let split = Self.splitForShowMore(browsedItems) { $0.isHidden }
            if split.more.contains(where: { store.isPickerItemSelected($0) }) { showsAllRows = true }
            let hostID = store.agentCatalogHostID
            Task { await store.refreshAgentQuota(hostID: hostID) }
        }
        .onChange(of: Self.composerTab(store)) { _, next in
            if searchQuery.isEmpty, selectedTab != .favorites {
                selectedTab = next
            }
        }
        .onChange(of: selectedTab) { _, tab in
            if case .command(let id) = tab { store.loadCommandModels(id: id) }
            showsAllRows = false
            hoveredModelID = nil
            favoritesForOrder = store.favoriteModelKeys
        }
        .onDisappear { store.modelPickerShortcutItems = [] }
        .onExitCommand {
            store.modelPickerOpen = false
        }
    }

    // MARK: - Column 1: Provider Rail

    /// The agents a server lists may not fit the picker's height: the rail scrolls, with no
    /// scroll bar (a legacy one would take 15 pt of its 46), and keeps the selected tab in view.
    @ViewBuilder
    private var providerRailColumn: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 5) {
                    railButton(
                        tab: .favorites,
                        disabled: false,
                        helpText: "已收藏模型"
                    ) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(selectedTab == .favorites ? palette.amber : palette.fgTertiary)
                    }

                    Rectangle()
                        .fill(palette.border)
                        .frame(width: 24, height: 1)

                    ForEach(railAgents) { preset in
                        let available = store.isAgentAvailableForComposer(preset)
                        let quotaState = available && store.showsAccountQuota(for: preset)
                            ? store.accountQuotaDisplayState(for: preset)
                            : .unsupported
                        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
                        let railHelp: String = {
                            guard available else {
                                return store.effectiveComposerIsLocal ? "\(preset.shortName) 当前不可用" : "远端主机由 Fugue CLI 接管"
                            }
                            if let summary = quotaState.railSummary(nowMs: nowMs) {
                                return "\(preset.shortName) · \(summary)"
                            }
                            return preset.shortName
                        }()
                        let warningDot = DeckQuotaColor.warningDotColor(maxUsedPercent: quotaState.maxActivePercent, palette: palette)
                        let liveQuotaHelp: (() -> String)? = (available && store.showsAccountQuota(for: preset)) ? {
                            let now = Date()
                            let liveState = store.accountQuotaDisplayState(for: preset, now: now)
                            let liveNowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
                            return liveState.tooltipText(nowMs: liveNowMs)
                        } : nil
                        railButton(
                            tab: .agent(preset),
                            disabled: !available,
                            helpText: railHelp,
                            liveHelpProvider: liveQuotaHelp
                        ) {
                            ZStack(alignment: .topTrailing) {
                                DeckProviderIcon(agent: preset, palette: palette, size: 22)
                                    .opacity(available ? 1.0 : 0.35)
                                if let warningDot {
                                    Circle()
                                        .fill(warningDot)
                                        .frame(width: 5.5, height: 5.5)
                                        .offset(x: 2, y: -2)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }

                    // The commands the user registered, apart from the agents' usual ones.
                    let commands = store.pickerAgentCommands
                    if !commands.isEmpty, !railAgents.isEmpty {
                        Rectangle()
                            .fill(palette.border)
                            .frame(width: 24, height: 1)
                    }
                    ForEach(commands) { command in
                        if let preset = command.preset {
                            railButton(
                                tab: .command(command.id),
                                disabled: false,
                                helpText: "\(command.display_name)\n你登记的命令，用的是 \(preset.shortName)"
                            ) {
                                DeckProviderIcon(agent: preset, palette: palette, size: 22)
                                    .commandMark(command.display_name, tile: 22, ink: palette.fg, paper: palette.sidebarBg)
                            }
                        }
                    }
                }
                // Inside the scrolled content: the first and last tiles clear the rounded corners.
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .onAppear {
                // The picker opens on the composer's agent, which may be below the fold.
                proxy.scrollTo(selectedTab, anchor: .center)
                DispatchQueue.main.async { proxy.scrollTo(selectedTab, anchor: .center) }
            }
            .onChange(of: selectedTab) { _, tab in
                // A click, or the composer's agent changing: no further than into view.
                proxy.scrollTo(tab)
            }
        }
        .frame(width: 46)
        .frame(maxHeight: .infinity)
        .background(palette.sidebarBg)
    }

    @ViewBuilder
    private func railButton<Content: View>(
        tab: RailTab,
        disabled: Bool,
        helpText: String,
        liveHelpProvider: (() -> String)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isTabSelected = selectedTab == tab
        let button = Button {
            if !disabled {
                selectedTab = tab
            }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(isTabSelected ? palette.selectedBg : Color.clear)
                    .frame(width: 32, height: 32)

                content()

                if isTabSelected {
                    HStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(palette.accent)
                            .frame(width: 2.5, height: 15)
                    }
                    .padding(.trailing, 2)
                }
            }
            .frame(width: 42, height: 32)
            // What the rail scrolls into view: the cell with the rail's 8 pt inset around it, so
            // a cell brought in at an end clears the picker's rounded corner.
            .background { Color.clear.frame(width: 1, height: 32 + 16).id(tab) }
            // The whole cell takes the click: its clear background is not hit-tested, which
            // left only the glyph (the 13 pt favourites star) to click.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        // The rail shows only icons; VoiceOver and UI scripts read their names.
        .accessibilityLabel(helpText)
        .accessibilityAddTraits(isTabSelected ? .isSelected : [])

        if let liveHelpProvider {
            button.deckLiveHelp(above: false, refreshInterval: 1.0, text: liveHelpProvider)
        } else {
            button.deckHelp(helpText)
        }
    }

    // MARK: - Column 2: Search + Model List

    @ViewBuilder
    private var modelListColumn: some View {
        let listed = listedRows
        let items = listed.rows
        let moreCount = listed.more
        // The "Show more" / "Show fewer" row at the end, counted as a row for the hover.
        let hasToggleRow = moreCount > 0 || showsAllRows
        let rowCount = items.count + (hasToggleRow ? 1 : 0)
        VStack(spacing: 0) {
            // Search Row (38pt high aligned with right column header)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)

                TextField("搜索全部模型…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.2))
                    .foregroundStyle(palette.fg)
                    .focused($searchFocused)

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }

                Button {
                    if let shownCommand { return store.loadCommandModels(id: shownCommand.id, refresh: true) }
                    let targetAgent: DeckAgentPreset? = {
                        if case .agent(let preset) = selectedTab { return preset }
                        return nil
                    }()
                    Task {
                        if let targetAgent {
                            await store.refreshDiscoveredModels(for: targetAgent)
                        } else {
                            await store.refreshAllDiscoveredModels()
                        }
                    }
                } label: {
                    if store.isDiscoveringModels {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.72)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgTertiary)
                    }
                }
                .buttonStyle(.plain)
                .deckHelp("刷新本机 CLI 可用模型列表")
                .accessibilityLabel("刷新模型列表")
            }
            .padding(.horizontal, 11)
            .frame(height: 38)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.border).frame(height: 1)
            }

            if !isSearching, let shownCommand {
                HStack(spacing: 6) {
                    Text(shownCommand.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                    Text("你登记的命令")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgTertiary)
                        .fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 13)
                .padding(.top, 9)
            }

            if items.isEmpty, !isSearching, let shownCommand {
                DeckCommandModelsPlaceholder(store: store, id: shownCommand.id, name: shownCommand.name, palette: palette)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                VStack(spacing: 7) {
                    Spacer()
                    Image(systemName: selectedTab == .favorites && searchQuery.isEmpty ? "star" : "magnifyingglass")
                        .font(.system(size: 18))
                        .foregroundStyle(palette.fgTertiary.opacity(0.6))
                    Text(
                        selectedTab == .favorites && searchQuery.isEmpty
                            ? "暂无收藏模型，点击星标加入常用"
                            : "未找到匹配的模型"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgTertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: Self.modelRowSpacing) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                modelListRow(item, shortcut: index < 9 ? index + 1 : nil)
                                    .id(item.id)
                            }
                            if hasToggleRow {
                                showMoreRow(moreCount: moreCount)
                            }
                        }
                        // Hover of the rows, from one hover over the whole list. With `.onHover` on
                        // each row, starring a model left the other rows without hover until the
                        // pointer left the list. The whole list is the shape, gaps between and
                        // inside rows included: hover follows hit-testable content, and the clear
                        // gaps dropped it for a moment as the pointer crossed a row.
                        //
                        // The row under the pointer is told by its place in the list shown
                        // (`modelRowIndex`), not by frames the rows report: the rows another tab,
                        // a search or a refreshed list took away stayed among those frames, at the
                        // places of the rows that replaced them, and the hover went to a row no
                        // longer shown (the two Codex rows of the favourites tab opened from
                        // Claude's, 2026-12-18).
                        .contentShape(Rectangle())
                        .onContinuousHover(coordinateSpace: .local) { phase in
                            let id: String?
                            switch phase {
                            case .active(let p):
                                id = Self.modelRowIndex(atY: p.y, count: rowCount).map {
                                    $0 < items.count ? items[$0].id : Self.showMoreRowID
                                }
                            case .ended: id = nil
                            }
                            if id != hoveredModelID { hoveredModelID = id }
                        }
                        .padding(6)
                    }
                    .onAppear {
                        // Opened with the model in use in view (it may be far down the list).
                        guard let current = items.first(where: { store.isPickerItemSelected($0) })?.id else { return }
                        proxy.scrollTo(current, anchor: .center)
                        DispatchQueue.main.async { proxy.scrollTo(current, anchor: .center) }
                    }
                }
            }
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               case .agent(let preset) = selectedTab,
               store.showsAccountQuota(for: preset),
               // The usual account's: not that of the conversation shown.
               !(store.composerIsOnOwnAccount && preset == store.effectiveComposerAgent) {
                DeckModelPickerQuotaFooter(
                    store: store,
                    agent: preset,
                    modelHint: store.quotaModelHint(for: preset),
                    palette: palette
                )
            }
        }
        .frame(width: 254)
        .frame(maxHeight: .infinity)
        .background(palette.canvasBg)
        // ⌘1…⌘9 pick the first rows shown (the app's ⌘-digit commands ask the store).
        .onChange(of: items.prefix(9).map(\.id), initial: true) { _, _ in
            store.modelPickerShortcutItems = Array(items.prefix(9))
        }
    }

    @ViewBuilder
    private func showMoreRow(moreCount: Int) -> some View {
        let hovered = hoveredModelID == Self.showMoreRowID
        let label = moreCount > 0 ? "显示更多（\(moreCount)）" : "收起"
        Button {
            showsAllRows = moreCount > 0
        } label: {
            HStack(spacing: 6) {
                Image(systemName: moreCount > 0 ? "chevron.down" : "chevron.up")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(palette.fgSecondary)
            .padding(.horizontal, 10)
            .frame(height: Self.modelRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hovered ? palette.hoverBg : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func modelListRow(_ item: DeckStore.DeckPickerModelItem, shortcut: Int?) -> some View {
        let selected = store.isPickerItemSelected(item)
        let starred = store.isFavoriteModel(agent: item.agent, modelID: item.modelID)
        // A terminal agent that cannot switch while it runs keeps its own models out of reach;
        // another agent's model still hands the conversation over.
        let locked = store.composerModelSwitch == .unavailable && item.agent == store.currentThreadAgentPreset

        DeckPickerModelRowView(
            item: item,
            selected: selected,
            starred: starred,
            hovered: hoveredModelID == item.id,
            locked: locked,
            lockedHelp: store.composerModelSwitchUnavailableReason,
            showAgentTag: !searchQuery.isEmpty || selectedTab == .favorites,
            shortcut: shortcut,
            palette: palette,
            onPick: {
                // Applied at once, no animation: the list, the levels and the chip only change
                // what they show, nothing moves.
                store.pickModelInPicker(item)
            },
            onToggleFavorite: {
                // The row stays where it is (the tab's order was taken when it was shown).
                store.toggleFavoriteModel(agent: item.agent, modelID: item.modelID)
            }
        )
    }

    // MARK: - Column 3: Docked Reasoning Effort

    @ViewBuilder
    private var effortAndOptionsColumn: some View {
        let isAppServer = store.effectiveComposerIsAppServer
        let isAntigravityOrchestrator = store.isEffectiveComposerAntigravityOrchestrator
        let curModel = store.effectiveComposerCatalogModel
        let efforts = store.effectiveComposerSupportedEfforts
        let curEffort = store.effectiveComposerEffort ?? curModel?.defaultEffort ?? efforts.first?.effort
        let lockedReason = store.composerModelSwitchUnavailableReason

        VStack(spacing: 0) {
            // 38pt Header matching Search bar height
            HStack(spacing: 6) {
                Text(isAntigravityOrchestrator ? "编排配置" : (!efforts.isEmpty ? "推理深度" : "运行选项"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                Spacer(minLength: 4)
                Text(curModel?.displayName ?? (store.composerAgentCommand == nil
                    ? store.effectiveComposerAgent.shortName : DeckModelPickerTrigger.modelTitle(store)))
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.fgTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 11)
            .frame(height: 38)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.border).frame(height: 1)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if isAntigravityOrchestrator {
                        antigravityOrchestratorOptionsView
                    } else if efforts.isEmpty {
                        Text(isAppServer ? "此模型无额外推理档位" : "当前模型使用默认推理策略")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgTertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(efforts) { opt in
                            let isSelected = curEffort.map { $0.caseInsensitiveCompare(opt.effort) == .orderedSame } ?? false
                            let isDefault = curModel?.defaultEffort.map { $0.caseInsensitiveCompare(opt.effort) == .orderedSame } ?? false
                            Button {
                                // Takes effect at once (typed into a terminal agent when it is idle).
                                store.pickEffortInPicker(opt.effort)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(opt.shortLabel)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(palette.fg)
                                    Spacer(minLength: 2)
                                    if isDefault && !isSelected {
                                        Text("默认")
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.fgTertiary)
                                    }
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(palette.accent)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isSelected ? palette.selectedBg : (hoveredEffort == opt.effort ? palette.hoverBg : Color.clear))
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(lockedReason != nil)
                            .onHover { inside in
                                if inside { hoveredEffort = opt.effort } else if hoveredEffort == opt.effort { hoveredEffort = nil }
                            }
                            .deckHelp(lockedReason ?? (opt.description.isEmpty ? opt.shortLabel : opt.description))
                        }
                    }

                }
                .padding(7)
            }
        }
        .frame(width: 228)
        .frame(maxHeight: .infinity)
        .background(palette.sidebarBg.opacity(0.72))
    }

    @ViewBuilder
    private var antigravityOrchestratorOptionsView: some View {
        let cfg = store.effectiveAntigravityOrchestratorConfig
        let planners = store.antigravityOrchestratorPlannerModels
        let executors = store.antigravityOrchestratorExecutorModels
        let plannerModel = store.effectiveAntigravityOrchestratorPlannerModel
        let executorModel = store.effectiveAntigravityOrchestratorExecutorModel

        VStack(alignment: .leading, spacing: 6) {
            orchestratorRoleBlock(
                title: "Planner",
                subtitle: "规划与审查",
                models: planners,
                selectedModelID: cfg.plannerModelID,
                efforts: plannerModel?.supportedEfforts ?? [],
                selectedEffort: cfg.plannerEffort,
                onSelectModel: { store.selectAntigravityOrchestratorPlanner(modelID: $0) },
                onSelectEffort: { store.selectAntigravityOrchestratorPlannerEffort($0) }
            )

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
                .padding(.vertical, 2)

            orchestratorRoleBlock(
                title: "Executor",
                subtitle: "搜索与执行",
                models: executors,
                selectedModelID: cfg.executorModelID,
                efforts: executorModel?.supportedEfforts ?? [],
                selectedEffort: cfg.executorEffort,
                onSelectModel: { store.selectAntigravityOrchestratorExecutor(modelID: $0) },
                onSelectEffort: { store.selectAntigravityOrchestratorExecutorEffort($0) }
            )

            if cfg.isSingleAgentEquivalent {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.accent)
                    Text("同模型同强度，将直接单模型运行")
                        .font(.system(size: 10.2))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.accentSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private func orchestratorRoleBlock(
        title: String,
        subtitle: String,
        models: [DeckAppServerModel],
        selectedModelID: String,
        efforts: [DeckReasoningEffortOption],
        selectedEffort: String,
        onSelectModel: @escaping (String) -> Void,
        onSelectEffort: @escaping (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 10.8, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            if models.isEmpty {
                Text("暂无可选模型")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            } else {
                VStack(spacing: 1.5) {
                    ForEach(models) { model in
                        let isSelected = model.model.caseInsensitiveCompare(selectedModelID) == .orderedSame
                        Button {
                            onSelectModel(model.model)
                        } label: {
                            HStack(spacing: 5) {
                                Text(model.displayName)
                                    .font(.system(size: 11.4, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? palette.fg : palette.fgSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 2)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(palette.accent)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 5.5)
                                    .fill(isSelected ? palette.selectedBg : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !efforts.isEmpty {
                HStack(spacing: 3) {
                    ForEach(efforts) { opt in
                        let isSelected = selectedEffort.caseInsensitiveCompare(opt.effort) == .orderedSame
                        Button {
                            onSelectEffort(opt.effort)
                        } label: {
                            Text(orchestratorCompactEffortLabel(opt.effort))
                                .font(.system(size: 10.2, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? palette.fg : palette.fgTertiary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(isSelected ? palette.selectedBg : palette.pillBg.opacity(0.65))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(isSelected ? palette.accent.opacity(0.65) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .deckHelp("\(title) 思考强度：\(opt.shortLabel)")
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func orchestratorCompactEffortLabel(_ effort: String) -> String {
        switch effort.lowercased() {
        case "low": return "Low"
        case "medium": return "Med"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        default: return effort.capitalized
        }
    }

    // MARK: - Bottom Bar: Speed + Permissions (`ComposerPickerFooter`)

    private var pickerBottomBar: some View {
        HStack(spacing: 10) {
            speedControl
            Spacer(minLength: 4)
            if store.effectiveComposerIsAppServer {
                permissionMenu
            }
        }
        .padding(.horizontal, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.sidebarBg)
    }

    /// Codex's speeds for the model in use: Standard and one segment per tier it lists (Fast,
    /// ...). Shown, not changed, for a Codex conversation Deck cannot send a speed to.
    @ViewBuilder
    private var speedControl: some View {
        let control = store.composerSpeedControl
        if control != .hidden {
            let reason: String? = {
                if case .disabled(let why) = control { return why }
                return nil
            }()
            let current = store.effectiveComposerServiceTier
            let tiers = store.effectiveComposerServiceTiers
            HStack(spacing: 2) {
                speedSegment(id: DeckServiceTier.standardID, bolts: 0, name: "标准", help: "标准速度",
                             checked: current == DeckServiceTier.standardID, enabled: reason == nil)
                ForEach(Array(tiers.enumerated()), id: \.element.id) { index, tier in
                    speedSegment(id: tier.id, bolts: index + 1, name: tier.name,
                                 help: tier.description.isEmpty ? tier.name : tier.description,
                                 checked: current == tier.id, enabled: reason == nil)
                }
            }
            .padding(2.5)
            .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 8))
            .opacity(reason == nil ? 1 : 0.55)
            .fixedSize()
            .contentShape(Rectangle())
            .deckHelp(reason ?? "")
        }
    }

    @ViewBuilder
    private func speedSegment(id: String, bolts: Int, name: String, help: String, checked: Bool, enabled: Bool) -> some View {
        let label = HStack(spacing: 3) {
            if bolts > 0 {
                HStack(spacing: 0) {
                    ForEach(0..<bolts, id: \.self) { _ in
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                    }
                }
                .foregroundStyle(checked ? palette.amber : palette.fgTertiary)
                .accessibilityHidden(true)
            }
            Text(name)
                .font(.system(size: 10.8, weight: checked ? .semibold : .medium))
        }
        .foregroundStyle(checked ? palette.fg : palette.fgTertiary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4.5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(checked ? palette.selectedBg : Color.clear)
        )
        .contentShape(Rectangle())
        if enabled {
            Button {
                store.selectComposerServiceTier(id)
            } label: {
                label
            }
            .buttonStyle(.plain)
            .deckHelp(help)
            .accessibilityLabel(name)
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            label
                .accessibilityElement(children: .combine)
        }
    }

    /// The permission mode the next turn runs with: the same modes as the composer's menu.
    private var permissionMenu: some View {
        let picked = store.effectiveComposerAccessMode
        return Menu {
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
        } label: {
            HStack(spacing: 5) {
                Image(systemName: picked.sfSymbol)
                    .font(.system(size: 10.5))
                Text(picked.shortLabel)
                    .font(.system(size: 11.2, weight: .medium))
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(palette.fgTertiary)
            }
            .foregroundStyle(picked == .fullAccess ? palette.amber : palette.fgSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .deckHelp("\(picked.label)：\(picked.subtitle)（随下一轮生效）")
        .accessibilityLabel("权限模式：\(picked.label)")
    }
}

/// In place of a registered command's models while it is asked for them, or when it listed none:
/// another look, its own default, or a model by name. Never the usual command's models.
private struct DeckCommandModelsPlaceholder: View {
    @Bindable var store: DeckStore
    let id: String
    let name: String
    let palette: DeckPalette

    @State private var modelName = ""

    var body: some View {
        VStack(spacing: 11) {
            if case .failed(let problem) = store.models(ofCommand: id) {
                VStack(spacing: 5) {
                    Text("没有查到 \(name) 的模型")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fg)
                    Text(problem.kind == .noModels ? "命令没有返回模型列表。可以用它自己的默认模型，或者直接填模型名。" : problem.reason)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgTertiary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // What keeps it from listing its models keeps it from starting, too.
                let startsAnyway = problem.kind == .noModels
                HStack(spacing: 7) {
                    DeckCardButton(title: "再查一次", palette: palette) { store.loadCommandModels(id: id, refresh: true) }
                    if startsAnyway, !store.hasActiveThread {
                        DeckCardButton(title: "用默认模型", primary: true, palette: palette) {
                            store.pickCommandModel(commandID: id, modelID: "")
                        }
                    } else if !startsAnyway, store.effectiveComposerIsLocal {
                        DeckCardButton(title: "打开设置…", palette: palette) {
                            DeckSettingsWindow.shared.show(store: store, page: .server(.agentCommands))
                        }
                    }
                }
                if startsAnyway {
                    HStack(spacing: 7) {
                        TextField("模型名", text: $modelName)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.leading)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fg)
                            .onSubmit(useTypedModel)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(palette.composerBg, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.borderStrong, lineWidth: 1))
                        DeckCardButton(title: "使用", palette: palette, action: useTypedModel)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
                Text("正在用 \(name) 查模型…")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgTertiary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        // Its models may not have been asked for yet: the picker opened on it.
        .task(id: id) { store.loadCommandModels(id: id) }
    }

    private func useTypedModel() {
        guard !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.pickCommandModel(commandID: id, modelID: modelName)
    }
}

private struct DeckPickerModelRowView: View {
    let item: DeckStore.DeckPickerModelItem
    let selected: Bool
    let starred: Bool
    let hovered: Bool
    /// The agent runs in a terminal and cannot switch: the row is shown, not picked.
    var locked = false
    var lockedHelp: String?
    let showAgentTag: Bool
    /// The row's `⌘N` (the first nine rows shown).
    var shortcut: Int?
    let palette: DeckPalette
    let onPick: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onPick) {
                HStack(spacing: 7) {
                    DeckProviderIcon(agent: item.agent, palette: palette, size: 15)

                    Text(item.displayName)
                        .font(.system(size: 12.2, weight: selected ? .semibold : .regular))
                        .foregroundStyle(palette.fg)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accent)
                    }

                    if showAgentTag {
                        Text(item.commandName ?? item.agent.shortName)
                            .font(.system(size: 9.8, weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(palette.fgTertiary)
                    } else if item.isDefault && !selected {
                        Text("默认")
                            .font(.system(size: 9.8, weight: .medium))
                            .foregroundStyle(palette.fgTertiary.opacity(0.85))
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(locked)
            .deckHelp(locked ? (lockedHelp ?? "") : "")

            // A command's models are listed by the command each time: none is kept as a favourite.
            if item.commandID == nil {
                Button(action: onToggleFavorite) {
                    Image(systemName: starred ? "star.fill" : "star")
                        .font(.system(size: 10.5))
                        .foregroundStyle(starred ? palette.amber : palette.fgTertiary)
                        .opacity((starred || hovered) ? 1 : 0)
                        // A 22 pt target, there even before the row shows its hover: a hidden
                        // glyph is not hit-tested, and the glyph alone is a 10 pt target.
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .deckHelp(starred ? "取消收藏" : "收藏此模型")
                .accessibilityLabel(starred ? "取消收藏" : "收藏此模型")
            }

            // Every row keeps the badge's width, so the stars stay in one column.
            Group {
                if let shortcut {
                    Text("⌘\(shortcut)")
                        .font(.system(size: 9.8, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.fgTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 4))
                        .fixedSize()
                        .accessibilityHidden(true)
                } else {
                    Color.clear
                }
            }
            .frame(width: DeckModelPickerPopover.shortcutBadgeWidth, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        // The list tells the hovered row by this height.
        .frame(height: DeckModelPickerPopover.modelRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? palette.selectedBg : (hovered ? palette.hoverBg : Color.clear))
        )
    }
}


