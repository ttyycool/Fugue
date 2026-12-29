import AppKit
import FugueStatusGlyphs
import SwiftUI

// MARK: - Tab Hover Preview Card

struct TabHoverPaneEntry: Identifiable, Equatable {
    let id: UUID
    let title: String
    let path: String
    let programName: String
    let focused: Bool
    let statusState: Int
    let statusLabel: String
    var hasStatus = false
}

/// What Build 1758 shows when the pointer rests on a tab: the tab's title and
/// path, then one row per pane once the tab has several panes or a program
/// reports status.
struct TabHoverCardContent: Equatable {
    let title: String
    let path: String
    let entries: [TabHoverPaneEntry]
    var session: String? = nil
    /// The agent's to-do list, when the tab's server reads one (`activity.todos`).
    var todos: TabHoverTodos? = nil
    var showsPanes: Bool { entries.count > 1 || entries.contains(where: \.hasStatus) }
}

/// The to-do list a tab's hover card shows under its title: the progress, then at most
/// `limit` items (the item worked on kept in view) and how many more there are.
struct TabHoverTodos: Equatable {
    static let limit = 8
    let list: AgentTodoList
    /// Every item is done (shown for the rest of the turn that finished it).
    let allDone: Bool

    var window: (skippedDone: Int, items: [AgentTodoItem], more: Int) { list.window(limit: Self.limit) }

    /// The list of the tab's agent: the focused pane's, else the first pane's (layout order)
    /// whose list is still shown (`AgentTodoCardRule`).
    static func of(_ panes: [TerminalPane]) -> TabHoverTodos? {
        for pane in panes {
            guard let activity = pane.serverActivity, let list = activity.todos else { continue }
            switch AgentTodoCardRule.visibility(list, blockTurn: activity.turn) {
            case .hidden: continue
            case .open: return TabHoverTodos(list: list, allDone: false)
            case .allDone: return TabHoverTodos(list: list, allDone: true)
            }
        }
        return nil
    }
}

enum TabHoverCardLogic {
    /// Size the card to its content, never narrower than the anchor row or
    /// tab less 2 pt (a 253 pt row gives 251, a 242 pt tab 240) nor wider than 280.
    static let maxWidth: CGFloat = 280
    static func cardSize(fitting: NSSize, anchorWidth: CGFloat) -> NSSize {
        NSSize(width: min(maxWidth, max(anchorWidth - 2, fitting.width - shadowInset * 2)).rounded(.up), height: fitting.height - shadowInset * 2)
    }
    /// Pad the card window 13 pt on every side for its own shadow
    /// (a 251×25 card sits in a 277×51 window); the shadow was fitted to 2x captures.
    static let shadowInset: CGFloat = 13
    /// Build 1973 SuperTip.SurfaceView / HoverCardView / HoverCardPaneButton geometry.
    static let cornerRadius: CGFloat = 10
    static let paneButtonInset: CGFloat = 5
    static let paneButtonCornerRadius: CGFloat = 5
    static let headerHorizontalInset: CGFloat = 15
    static let hairlineOpacity = 0.08
    static let darkHairlineOpacity = 0.16
    static let shadowOpacity = 0.12
    static let shadowRadius: CGFloat = 4
    static let shadowOffset: CGFloat = 2

    static func entries(for tabID: UUID, in model: WorkspaceModel) -> [TabHoverPaneEntry] {
        guard !model.isClosed, let tab = model.tabs.first(where: { $0.id == tabID }) else { return [] }
        return tab.paneIDs.compactMap { paneID in
            guard let pane = model.panes[paneID] else { return nil }
            let status = pane.tabAttention ?? pane.activityRecords.values.sorted { $0.priority == $1.priority ? $0.id < $1.id : $0.priority < $1.priority }.first
            return TabHoverPaneEntry(
                id: pane.id,
                title: pane.displayTitle,
                path: pane.displayPath,
                programName: pane.programName,
                focused: tab.focused == pane.id,
                statusState: status?.state ?? 0,
                statusLabel: status.map { $0.message.isEmpty ? $0.stateLabel : $0.message } ?? "",
                hasStatus: status != nil
            )
        }
    }

    static func content(for tabID: UUID, in model: WorkspaceModel) -> TabHoverCardContent? {
        guard let tab = model.tabs.first(where: { $0.id == tabID }) else { return nil }
        let entries = entries(for: tabID, in: model)
        guard !entries.isEmpty else { return nil }
        let focused = entries.first(where: \.focused) ?? entries[0]
        let panes = tab.paneIDs.compactMap { model.panes[$0] }
        let todos = TabHoverTodos.of(panes.filter { $0.id == tab.focused } + panes.filter { $0.id != tab.focused })
        if let label = tab.label, !label.isEmpty { return TabHoverCardContent(title: label, path: "", entries: entries, todos: todos) }
        return TabHoverCardContent(title: focused.title, path: focused.path, entries: entries, todos: todos)
    }

    /// Screen frame for a card of `size` beside the hovered tab row.
    static func frame(size: NSSize, row: NSRect, style: WorkspaceTabStyle, screen: NSRect) -> NSRect {
        var origin: NSPoint
        switch style {
        // Baseline: 4 pt below a horizontal tab; beside a sidebar row, 4 pt out and 1 pt below its top.
        case .above: origin = NSPoint(x: row.midX - size.width / 2, y: row.minY - size.height - 4)
        case .left: origin = NSPoint(x: row.maxX + 4, y: row.maxY - 1 - size.height)
        case .right: origin = NSPoint(x: row.minX - 4 - size.width, y: row.maxY - 1 - size.height)
        }
        origin.x = min(max(screen.minX + 8, origin.x), screen.maxX - size.width - 8)
        origin.y = min(max(screen.minY + 8, origin.y), screen.maxY - size.height - 8)
        return NSRect(origin: NSPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: size)
    }

    static func focusPane(tabID: UUID, paneID: UUID, in model: WorkspaceModel) {
        guard !model.isClosed, model.tabs.contains(where: { $0.id == tabID }) else { return }
        model.selectTab(tabID)
        model.focus(paneID)
    }
}

final class TabHoverCardController {
    /// Build 1758 measured: the card appears ~0.73 s after the pointer settles,
    /// follows the pointer to other tabs at once while shown, and lingers
    /// ~0.33 s after the pointer leaves before a 0.1 s fade.
    static var hoverDelay: TimeInterval = 0.72
    static var lingerDelay: TimeInterval = 0.33
    static var fadeDuration: TimeInterval = 0.1
    private weak var parentWindow: NSWindow?
    private weak var model: WorkspaceModel?
    private(set) var hoveredTabID: UUID?
    private var hoverAnchorScreenRect: NSRect = .zero
    private var hoverStyle: WorkspaceTabStyle = .above
    private var showTimer: Timer?
    private var dismissTimer: Timer?
    private var pointerInsideCard = false
    private(set) var panel: NSPanel?
    private var hostingView: NSHostingView<TabHoverCardView>?
    private(set) var presentedTabID: UUID?
    var hasPendingShowTimer: Bool { showTimer != nil }
    /// the Activity panel shows the same card, with the session under the title.
    private var activityPanel = false
    private var deactivateObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private var menuObserver: NSObjectProtocol?

    private final class TabHoverCardPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    init() {
        deactivateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            self?.dismissImmediately()
        }
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, let parent = self.parentWindow,
                  notification.object as? NSWindow === parent else { return }
            self.dismissImmediately()
        }
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.dismissImmediately()
        }
    }

    deinit {
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        if let menuObserver { NotificationCenter.default.removeObserver(menuObserver) }
        dismissImmediately()
    }

    private func canPresent(tabID: UUID, window: NSWindow, model: WorkspaceModel) -> Bool {
        guard !model.isClosed,
              window.isVisible, !model.showPalette, activityPanel || !model.showActivity, !model.showSessionPopup, !model.showSettings,
              model.pathBrowser == nil, model.tabDragging.state == nil, model.paneDragging.payload == nil,
              window.attachedSheet == nil, NSApp.modalWindow == nil, NSEvent.pressedMouseButtons == 0,
              model.tabs.contains(where: { $0.id == tabID }) else {
            return false
        }
        if let workspaceWindow = window as? WorkspaceWindow,
           workspaceWindow.model.isClosed || (workspaceWindow.model.showSettings && workspaceWindow.model.settingsBlocksInput) {
            return false
        }
        if NSApp.activationPolicy() == .regular, !(NSApp.isActive && window.isKeyWindow) {
            return false
        }
        return true
    }

    func updateHover(
        tabID: UUID?,
        screenRect: NSRect,
        style: WorkspaceTabStyle,
        window: NSWindow?,
        model: WorkspaceModel?,
        activityPanel: Bool = false
    ) {
        self.activityPanel = activityPanel
        guard let tabID, let window, let model, canPresent(tabID: tabID, window: window, model: model)
        else {
            hoveredTabID = nil
            showTimer?.invalidate(); showTimer = nil
            scheduleDismissIfNeeded()
            return
        }
        dismissTimer?.invalidate(); dismissTimer = nil
        self.parentWindow = window
        self.model = model
        self.hoverAnchorScreenRect = screenRect
        self.hoverStyle = style
        if presentedTabID == tabID, panel != nil {
            hoveredTabID = tabID
            return
        }
        if presentedTabID != nil, panel != nil {
            hoveredTabID = tabID
            presentImmediately(tabID: tabID, screenRect: screenRect, style: style, window: window, model: model)
            return
        }
        if hoveredTabID == tabID, showTimer != nil { return }
        hoveredTabID = tabID
        showTimer?.invalidate()
        showTimer = Timer.scheduledTimer(withTimeInterval: Self.hoverDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.showTimer = nil
            guard self.hoveredTabID == tabID else { return }
            if NSApp.activationPolicy() == .regular,
               !self.hoverAnchorScreenRect.contains(NSEvent.mouseLocation) {
                self.hoveredTabID = nil
                self.dismissImmediately()
                return
            }
            self.presentImmediately(tabID: tabID, screenRect: self.hoverAnchorScreenRect, style: self.hoverStyle, window: window, model: model)
        }
    }

    func presentImmediately(
        tabID: UUID,
        screenRect: NSRect,
        style: WorkspaceTabStyle,
        window: NSWindow,
        model: WorkspaceModel
    ) {
        showTimer?.invalidate(); showTimer = nil
        dismissTimer?.invalidate(); dismissTimer = nil
        guard canPresent(tabID: tabID, window: window, model: model),
              var content = TabHoverCardLogic.content(for: tabID, in: model) else {
            dismissImmediately()
            return
        }
        self.parentWindow = window
        self.model = model
        if activityPanel { content.session = model.workspaceName }
        let cardView = TabHoverCardView(
            content: content,
            dark: model.dark,
            themeRecord: model.theme,
            interfaceAppearance: model.interfaceAppearance,
            onHoverCard: { [weak self] inside in
                self?.pointerInsideCard = inside
                if inside {
                    self?.dismissTimer?.invalidate(); self?.dismissTimer = nil
                } else if self?.hoveredTabID == nil {
                    self?.scheduleDismissIfNeeded()
                }
            },
            onSelectPane: { [weak self, weak model] paneID in
                guard let model else { return }
                self?.dismissImmediately()
                if NSApp.activationPolicy() == .regular {
                    if !TerminalView.appIsActive() {
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    if let workspaceWindow = model.window as? WorkspaceWindow, !workspaceWindow.isKeyWindow {
                        workspaceWindow.makeKeyAndOrderFront(nil)
                    }
                }
                TabHoverCardLogic.focusPane(tabID: tabID, paneID: paneID, in: model)
            },
            minWidth: screenRect.width - 2
        )
        let host: NSHostingView<TabHoverCardView>
        if let existingHost = hostingView {
            existingHost.rootView = cardView
            existingHost.invalidateIntrinsicContentSize()
            existingHost.layoutSubtreeIfNeeded()
            host = existingHost
        } else {
            let createdHost = NSHostingView(rootView: cardView)
            hostingView = createdHost
            host = createdHost
        }
        let inset = TabHoverCardLogic.shadowInset
        let cardSize = TabHoverCardLogic.cardSize(fitting: host.fittingSize, anchorWidth: screenRect.width)
        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
            if panel.contentView !== host {
                panel.contentView = host
            }
        } else {
            let created = TabHoverCardPanel(
                contentRect: NSRect(origin: .zero, size: cardSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.level = .popUpMenu
            created.hidesOnDeactivate = true
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.transient, .ignoresCycle]
            created.contentView = host
            self.panel = created
            panel = created
        }
        panel.ignoresMouseEvents = !content.showsPanes
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(TabHoverCardLogic.frame(size: cardSize, row: screenRect, style: style, screen: visibleFrame).insetBy(dx: -inset, dy: -inset), display: true)
        panel.appearance = NSAppearance(named: model.dark ? .darkAqua : .aqua)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.alphaValue = 1
        // Order relative to the owning window so attaching/showing the hover card never
        // promotes a background WorkspaceWindow above WorkspaceSettingsWindow.
        panel.order(.above, relativeTo: window.windowNumber)
        presentedTabID = tabID
    }

    private func scheduleDismissIfNeeded() {
        guard panel != nil, dismissTimer == nil else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: Self.lingerDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.dismissTimer = nil
            if self.hoveredTabID == nil && !self.pointerInsideCard { self.fadeOut() }
        }
    }

    private func fadeOut() {
        guard let panel else { return }
        presentedTabID = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fadeDuration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel, self.presentedTabID == nil else { return }
            self.dismissImmediately()
        })
    }

    func dismissImmediately() {
        showTimer?.invalidate(); showTimer = nil
        dismissTimer?.invalidate(); dismissTimer = nil
        hoveredTabID = nil
        presentedTabID = nil
        pointerInsideCard = false
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
        hostingView = nil
    }
}

struct TabHoverCardView: View {
    let content: TabHoverCardContent
    let dark: Bool
    let themeRecord: WorkspaceTheme?
    let interfaceAppearance: WorkspaceInterfaceAppearance
    let onHoverCard: (Bool) -> Void
    let onSelectPane: (UUID) -> Void
    /// The anchor row or tab less 2 pt; laying out at this width keeps the
    /// measured height that of the visible card (narrower, the text would wrap).
    var minWidth: CGFloat = 251

    var body: some View {
        let theme = TerminalTheme(dark: dark, theme: themeRecord, interface: interfaceAppearance)
        let headerExtraHorizontal = TabHoverCardLogic.headerHorizontalInset - TabHoverCardLogic.paneButtonInset
        let cardShape = RoundedRectangle(cornerRadius: TabHoverCardLogic.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 2.5) {
            (Text(verbatim: content.title).font(.system(size: 12, weight: .medium)).foregroundColor(theme.foreground)
                + Text(verbatim: content.path.isEmpty ? "" : " " + content.path).font(.system(size: 12)).foregroundColor(theme.tertiary))
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, headerExtraHorizontal)
                .accessibilityIdentifier("fugue-tab-hover-card-title")
            if let session = content.session {
                Text(session).font(.system(size: 11, weight: .medium)).foregroundStyle(theme.foreground.opacity(0.5))
                    .padding(.horizontal, headerExtraHorizontal).padding(.top, -0.5)
            }
            if let todos = content.todos {
                TabHoverTodoSection(todos: todos, dark: dark, theme: theme)
                    .padding(.horizontal, headerExtraHorizontal)
                    .padding(.top, 3)
                    .padding(.bottom, content.showsPanes ? 2 : 0)
            }
            if content.showsPanes {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(content.entries) { entry in
                        TabHoverPaneRow(entry: entry, dark: dark, theme: theme) {
                            onSelectPane(entry.id)
                        }
                    }
                }
            }
        }
        .padding(.top, content.showsPanes ? 8.5 : 4.5)
        .padding(.bottom, content.showsPanes ? TabHoverCardLogic.paneButtonInset : content.todos != nil ? 8.5 : 5.5)
        .padding(.horizontal, TabHoverCardLogic.paneButtonInset)
        .frame(minWidth: min(minWidth, TabHoverCardLogic.maxWidth), maxWidth: TabHoverCardLogic.maxWidth, alignment: .leading)
        .background(cardShape.fill(theme.raisedSurface))
        .overlay(cardShape.strokeBorder(Color.white.opacity(dark ? 0.08 : 0.5), lineWidth: 1))
        // Build 1758/1853/1973 draws the card's own soft shadow inside a padded window
        // (no system window shadow): a 0.5 pt hairline and a 4 pt blur, 2 pt down.
        .background(cardShape.stroke(Color.black.opacity(dark ? TabHoverCardLogic.darkHairlineOpacity : TabHoverCardLogic.hairlineOpacity), lineWidth: 0.5))
        .shadow(color: .black.opacity(TabHoverCardLogic.shadowOpacity), radius: TabHoverCardLogic.shadowRadius, y: TabHoverCardLogic.shadowOffset)
        .onHover(perform: onHoverCard)
        .padding(TabHoverCardLogic.shadowInset)
        .environment(\.colorScheme, dark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-tab-hover-card")
    }
}

/// The tab's to-do list in its hover card: "To-dos 3/7" with a thin bar, then the items with
/// a filled check (done, muted, struck through), a half circle (in progress, accent, its active
/// text) or an empty circle (pending), the marks Fugue Agents' card draws.
struct TabHoverTodoSection: View {
    let todos: TabHoverTodos
    let dark: Bool
    let theme: TerminalTheme

    private var accent: Color { theme.accentSolid }
    private var green: Color { Color(hex: 0x599578) }

    var body: some View {
        let list = todos.list
        let window = todos.window
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(todos.allDone ? L("All to-dos done") : L("To-dos"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(todos.allDone ? green : theme.foreground.opacity(0.5))
                Text(list.progressText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.foreground.opacity(0.5))
                TabHoverTodoBar(fraction: list.fraction, fill: todos.allDone ? green : accent, track: theme.foreground.opacity(dark ? 0.14 : 0.09))
                    .frame(width: 44, height: 3)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fugue-tab-hover-todos")
            if window.skippedDone > 0 {
                row(symbol: AgentTodoStatus.completed.symbolName, text: L(format: "%d done", window.skippedDone), color: theme.tertiary, glyphColor: green.opacity(0.75), struck: false)
            }
            ForEach(Array(window.items.enumerated()), id: \.offset) { _, item in
                switch item.status {
                case .completed:
                    row(symbol: item.status.symbolName, text: item.text, color: theme.tertiary, glyphColor: green.opacity(0.75), struck: true)
                case .in_progress:
                    row(symbol: item.status.symbolName, text: item.shownText, color: accent, glyphColor: accent, struck: false, weight: .medium)
                case .pending, .cancelled:
                    row(symbol: item.status.symbolName, text: item.text, color: theme.secondary, glyphColor: theme.tertiary, struck: false)
                }
            }
            if window.more > 0 {
                Text(L(format: "%d more", window.more))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.tertiary)
                    .padding(.leading, 17)
            }
        }
    }

    private func row(symbol: String, text: String, color: Color, glyphColor: Color, struck: Bool, weight: Font.Weight = .regular) -> some View {
        HStack(alignment: .center, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(glyphColor)
                .frame(width: 12, alignment: .center)
            Text(verbatim: text)
                .font(.system(size: 11.5, weight: weight))
                .foregroundStyle(color)
                .strikethrough(struck, color: color.opacity(0.6))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// A thin progress bar: a track and its filled part, rounded.
struct TabHoverTodoBar: View {
    let fraction: Double
    let fill: Color
    let track: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(fill).frame(width: max(fraction > 0 ? geo.size.height : 0, geo.size.width * fraction))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct TabHoverPaneRow: View {
    let entry: TabHoverPaneEntry
    let dark: Bool
    let theme: TerminalTheme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: TabHoverCardLogic.paneButtonCornerRadius, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .center, spacing: 4) {
                    Group {
                        if let glyph = ProgramIconCatalog.headerImage(for: entry.programName) {
                            Image(nsImage: glyph).resizable().aspectRatio(contentMode: .fit)
                        } else {
                            Image(systemName: processSymbol(entry.programName.isEmpty ? entry.title : entry.programName))
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundStyle(theme.foreground)
                    .frame(width: 12, height: 12)
                    Text(verbatim: entry.title)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.foreground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if entry.hasStatus {
                        Text(entry.statusLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(entry.statusState == 4 ? Color(hex: 0xc75e73) : entry.statusState == 3 ? Color(hex: 0xb18a4c) : entry.statusState == 2 ? Color(hex: 0x599578) : theme.secondary)
                            .lineLimit(1)
                    }
                }
                if !entry.path.isEmpty {
                    Text(entry.path)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 16)
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 4.5)
            .contentShape(rowShape)
            .background(rowShape.fill(theme.foreground.opacity(hovering ? (dark ? 0.12 : 0.06) : 0)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show this pane: \(entry.title)")
        .onHover { hovering = $0 }
    }
}
