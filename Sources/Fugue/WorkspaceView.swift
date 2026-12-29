import SwiftUI
import AppKit
import CTerminal
import FugueCodingAgents
import FugueStatusGlyphs

private struct PresentedPaneFrame: Identifiable {
    let pane: TerminalPane
    let rect: NSRect
    let layer: Double
    let corners: RectangleCornerRadii
    let chrome: PaneHeaderChromeInsets
    var id: UUID { pane.id }
}
private struct PresentedDividerFrame: Identifiable {
    let geometry: PaneDividerFrame
    let groupID: UUID?
    let layer: Double
    var id: UUID { geometry.id }
}
private struct PresentedFloatingFrame: Identifiable {
    let group: FloatingPaneGroup
    let rect: NSRect
    let layer: Double
    var id: UUID { group.id }
}
private struct WorkspaceCanvasSnapshot {
    var panes: [PresentedPaneFrame] = []
    var dividers: [PresentedDividerFrame] = []
    var floating: [PresentedFloatingFrame] = []
}
private struct WorkspaceMotionIdentity: Equatable {
    let layout: PaneLayout
    let floatingIDs: [UUID]
    let floatingLayouts: [PaneLayout]
    let zoomed: UUID?
}

private struct ZoomSiblingAppearance: ViewModifier {
    let hidden: Bool
    let animation: Animation?
    let rect: NSRect
    let bounds: NSRect
    func body(content: Content) -> some View {
        content.opacity(hidden ? 0 : 1)
            .scaleEffect(hidden ? 0.9 : 1, anchor: UnitPoint(
                x: rect.midX / max(1, bounds.width), y: rect.midY / max(1, bounds.height)))
            .animation(animation, value: hidden)
            .allowsHitTesting(!hidden).accessibilityHidden(hidden)
    }
}

struct WorkspaceView: View {
    @ObservedObject private var chromeState: WorkspaceWindowChromeState

    init(chromeState: WorkspaceWindowChromeState) {
        self.chromeState = chromeState
    }

    init(model: WorkspaceModel) {
        self.chromeState = WorkspaceWindowChromeState(activeSession: model)
    }

    var body: some View {
        WorkspaceSessionContentView(model: chromeState.activeSession)
            .background {
                WorkspaceSettingsPresenter(chromeState: chromeState, model: chromeState.activeSession)
                    .frame(width: 0, height: 0)
            }
    }
}

// The marks of the slot a dragged tab would take. Each observes the slot itself (`TabDropIndicator`),
// so a mark that moves or goes renders these and not the window's whole content.

/// A line before row `index` of a session's tabs, or after its last row.
private struct TabDropLine: View {
    @ObservedObject var drop: TabDropIndicator
    let session: UUID, index: Int, total: Int, vertical: Bool, color: Color
    var body: some View {
        if let target = drop.target, target.session == session,
           target.index == index || (index == total - 1 && target.index >= total) {
            let before = target.index == index
            Capsule().fill(color)
                .frame(width: vertical ? nil : 2, height: vertical ? 2 : nil)
                .padding(vertical ? .horizontal : .vertical, vertical ? 10 : 3)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: vertical ? (before ? .top : .bottom) : (before ? .leading : .trailing))
                .offset(x: vertical ? 0 : (before ? -1 : 1) * (PaneGeometry.tabSpacing / 2 + 1), y: vertical ? (before ? -1 : 1) : 0)
                .allowsHitTesting(false)
        }
    }
}

/// The tint of the session the tab would move into.
private struct TabDropSessionHighlight: View {
    @ObservedObject var drop: TabDropIndicator
    let session: UUID, color: Color
    var body: some View {
        if drop.target?.session == session {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color.opacity(0.12))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(color.opacity(0.45), lineWidth: 1))
                .padding(.horizontal, 4).allowsHitTesting(false)
        }
    }
}

/// The row under the list where a tab held there would start a session of its own.
private struct TabDropNewSessionRow: View {
    @ObservedObject var drop: TabDropIndicator
    let title: String, color: Color, width: CGFloat
    var body: some View {
        if drop.target == .newSession {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
                .frame(maxWidth: .infinity).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(color.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                .padding(.horizontal, 4).padding(.top, SessionDragGeometry.gap)
                .frame(width: width).allowsHitTesting(false)
        }
    }
}

private struct WorkspaceSessionContentView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var tabDragging: TabReorderController
    @ObservedObject private var sessionDragging: SessionDragController
    @ObservedObject private var sessionStore: WorkspaceSessionStore
    @ObservedObject private var remoteHosts = RemoteHostManager.shared
    @StateObject private var shortcutHints = TabShortcutHintMonitor()
    init(model: WorkspaceModel) {
        self.model = model
        tabDragging = model.tabDragging
        sessionDragging = model.sessionDragging
        sessionStore = model.sessionStore
    }
    private var displayedTabs: [WorkspaceTab] {
        guard let drag = tabDragging.presentation, drag.style == model.tabStyle, drag.revision == model.paneGeometryRevision else { return model.tabs }
        let order = drag.displayOrder(model.tabs.map(\.id))
        let indexed = Dictionary(uniqueKeysWithValues: model.tabs.map { ($0.id, $0) })
        return order.compactMap { indexed[$0] }
    }
    @State private var viewportSize = NSSize.zero
    @State private var collapsedActivityGroups: Set<String> = []
    /// The selected sidebar row's frame in the session list (false) and the Activity list (true).
    @State private var selectedRowFrames: [Bool: CGRect] = [:]
    @State private var activityMorph: SidebarActivityMorph?
    @State private var sessionButtonHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var theme: TerminalTheme { TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance, paneStyle: model.paneStyle) }
    private var motionEnabled: Bool { model.animationStyle.allowsMotion(reduceMotion: reduceMotion) }
    private var layoutAnimation: Animation? { model.animationStyle.animation(reduceMotion: reduceMotion) }
    /// Build 1853 (60 fps): the outgoing sidebar list is nearly gone ~100 ms after the toggle,
    /// and the incoming one fades in from ~130 ms over ~140 ms.
    private var listSwap: AnyTransition {
        guard motionEnabled else { return .identity }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.13)),
                           removal: .opacity.animation(.easeOut(duration: 0.1)))
    }
    private var chromeAnimation: Animation? { model.animationStyle.animation(chrome: true, reduceMotion: reduceMotion) }
    private func paneTransition(_ rect: NSRect, in bounds: NSRect) -> AnyTransition {
        guard motionEnabled else { return .identity }
        // The pane retreats toward its centre while fading. Keep
        // that short lifecycle transition separate from surviving panes' layout.
        // position() occupies the canvas, so its default centre is not the
        // pane's centre. Express the pane centre in that canvas coordinate space.
        let anchor = UnitPoint(x: rect.midX / max(1, bounds.width),
                               y: rect.midY / max(1, bounds.height))
        return AnyTransition.opacity.combined(with:.scale(scale:0.9,anchor:anchor))
            .animation(layoutAnimation)
    }

    /// SwiftUI looks literal strings up in the interface language set in Settings.
    var body: some View { workspaceBody.environment(\.locale, model.language.locale) }
    private var workspaceBody: some View {
        ZStack(alignment: .top) {
            WorkspaceMaterialSurface(appearance: model.interfaceAppearance, role: .window, dark: model.dark,
                                     tint: model.theme?.resolvedRoles.background ?? theme.colors.background, radius: 14, paneStyle: model.paneStyle).ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
            if !model.interfaceAppearance.isGlass && model.interfaceAppearance.tintWithTheme && model.windowActive { theme.windowSurface.ignoresSafeArea() }
            HStack(spacing: 0) {
                if model.tabStyle == .left {
                    SidebarCollapsibleColumn(visible: model.sidebarVisible, width: model.sidebarWidth, edge: .leading, motion: chromeAnimation) { revealed in
                        sidebar(revealed: revealed)
                    }
                }
                mainContent.zIndex(1)
                if model.tabStyle == .right {
                    SidebarCollapsibleColumn(visible: model.sidebarVisible, width: model.sidebarWidth, edge: .trailing, motion: chromeAnimation) { revealed in
                        sidebar(revealed: revealed)
                    }
                }
            }
            .transaction(value: model.sidebarVisible) { holdTerminalGrids(during: &$0) }
            .animation(chromeAnimation, value: model.sidebarVisible)
            let sessionPage = model.tabStyle.isSidebar && model.showSessionPopup
            Color.black.opacity(model.showPalette || sessionPage ? 0.1 : 0).ignoresSafeArea()
                .animation(motionEnabled ? .easeOut(duration: 0.15) : nil, value: model.showPalette || sessionPage)
                // Clicks pass through: the window dismisses the palette on mouse-down outside it.
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .coordinateSpace(name: "fugue-workspace-root")
        .onPreferenceChange(SidebarChromeGeometryKey.self) { model.sidebarChromeFrames = (model.tabStyle.isSidebar && model.sidebarVisible) ? $0 : [:] }
        .overlay(alignment: .topLeading) {
            WindowControls(center: ChromeTitlebarMetrics.trafficLightsCenter(paneStyle: model.paneStyle, tabStyle: model.tabStyle))
                .frame(width: 100, height: 50)
        }
        .overlay(alignment: .topLeading) {
            if model.tabStyle.isSidebar {
                let origin = ChromeTitlebarMetrics.sidebarToggleOrigin(
                    tabStyle: model.tabStyle,
                    paneStyle: model.paneStyle,
                    viewportWidth: viewportSize.width
                )
                sidebarToggle
                    .frame(width: ChromeTitlebarMetrics.sidebarToggleSize.width, height: ChromeTitlebarMetrics.sidebarToggleSize.height)
                    .offset(x: origin.x, y: origin.y)
            }
        }
        .overlay(alignment: .top) {
            // Build 1758: with a sidebar, Change Session is a palette page.
            if model.tabStyle.isSidebar && model.showSessionPopup {
                WorkspaceSessionPopup(model: model, isPresented: $model.showSessionPopup, style: .palette)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(model.dark ? 0.14 : 0.5), lineWidth: 1))
                    .shadow(color: .black.opacity(0.2), radius: 30, y: 12)
                    .transientOverlayFrame("sessionPage", model: model)
                    .padding(.top, 92)
            }
        }
        .overlay(alignment: .top) {
            // Mount for synchronous focus without imposing the palette's size on the workspace.
            CommandPalette(model: model, viewportSize: viewportSize)
                // Animate the opening chrome without interpolating command-list
                // geometry or a simultaneous workspace resize.
                .transaction { $0.animation = nil }
                .transientOverlayFrame("palette", model: model)
                .padding(.top, 92)
                .opacity(model.showPalette ? 1 : 0)
                .scaleEffect(model.showPalette ? 1 : 0.98, anchor: .top)
                .animation(motionEnabled ? .easeOut(duration: 0.15) : nil, value: model.showPalette)
                .allowsHitTesting(model.showPalette)
                .accessibilityHidden(!model.showPalette)
        }
        .overlay(alignment: model.notifications.position.alignment) {
            WorkspaceNoticeHost(applicationLinks: model.applicationLinks, updater: FugueAppUpdater.shared, model: model,
                                dark: model.dark, position: model.notifications.position,
                                restoreFocus: model.restoreTerminalFocus).padding(12).padding(.top, model.notifications.position.isTop ? 48 : 0)
        }
        .overlay(alignment:.bottom) {
            if let controller=model.shortcutController {
                ShortcutSequenceHintView(model:model,controller:controller).padding(.bottom,26)
            }
        }
        .background {
            WorkspaceAppearanceProbe(model: model).frame(width: 0, height: 0)
            WindowShortcutHintAttacher(monitor: shortcutHints).frame(width: 0, height: 0)
            GeometryReader { geometry in
                Color.clear.onAppear { viewportSize = geometry.size }
                    .onChange(of: geometry.size) { _, size in viewportSize = size }
            }
        }
        .ignoresSafeArea()
        .foregroundStyle(theme.foreground)
        .environment(\.shortcutTipPalette, ShortcutTipPalette(theme: theme))
        .environment(\.chromeHoverForeground, theme.chromeInk)
        .preferredColorScheme(model.colorScheme == .auto ? nil : (model.dark ? .dark : .light))
        .environment(\.workspaceTheme, model.theme)
        .environment(\.workspaceInterface, model.interfaceAppearance)
        .environment(\.workspaceWindowActive, model.windowActive)
        .environment(\.shellIconTheme, model.shellIconTheme)
        .alert("Unable to open terminal", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            if !model.tabStyle.isSidebar {
                // The pane canvas below is laid out over the toolbar band; keep the
                // toolbar on top so its controls receive the pointer (hover and clicks).
                topBar.frame(height: model.toolbarHeight).background(TitlebarDragArea()).zIndex(10)
            }
                if let tab = model.currentTab {
                    canvas(tab).id(tab.id)
                    .overlay { if model.onboardingTabID == tab.id { OnboardingView(model: model).clipShape(RoundedRectangle(cornerRadius: model.paneGeometry.cornerRadius)) } }
                    .padding(.leading, model.paneGeometry.leadingInset)
                    .padding(.trailing, model.paneGeometry.trailingInset)
                    .padding(.bottom, model.paneGeometry.outerInset)
                    .padding(.top, model.paneGeometry.topInset)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func shortcutTooltip(_ title: String, actionID: String, fallback: String) -> ShortcutTip {
        ShortcutTip(title, actionID: actionID, fallback: fallback, controller: model.shortcutController)
    }

    private func makeWorkspaceHeaderMenu() -> NSMenu {
        let menu = NSMenu(title: model.workspaceName)
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil
        menu.addItem(ClosureMenuItem(title: L("New Tab"), symbol: "plus", keyEquivalent: "t", modifiers: .command, enabled: admitted) { [weak model] in
            model?.newTab()
        })
        menu.addItem(ClosureMenuItem(title: L("Change Session…"), symbol: "arrow.left.arrow.right.square", enabled: admitted) { [weak model] in
            model?.toggleSessionPopup()
        })
        menu.addItem(ClosureMenuItem(title: L("New Session"), symbol: "rectangle.stack.badge.plus", enabled: admitted) { [weak model] in
            _ = model?.createSession()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: L("Rename Session…"), symbol: "pencil", enabled: admitted) { [weak model] in
            model?.renameWorkspace()
        })
        menu.addItem(ClosureMenuItem(title: L("Close Session"), symbol: "xmark.square", enabled: admitted) { [weak model] in
            guard let model else { return }
            model.requestCloseSession(model.controlID)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: L("New Window"), symbol: "macwindow.badge.plus", keyEquivalent: "n", modifiers: .command, enabled: admitted) { [weak model] in
            if let registry = model?.sessionRegistry ?? model?.sessionStore.registry {
                registry.openNewWindow()
            } else {
                NSApp.sendAction(#selector(AppDelegate.newWindow(_:)), to: NSApp.delegate, from: nil)
            }
        })
        menu.addItem(ClosureMenuItem(title: L("Close Window"), symbol: "xmark.rectangle", keyEquivalent: "w", modifiers: [.command, .shift], enabled: admitted) { [weak model] in
            model?.window?.performClose(nil)
        })
        menu.addItem(.separator())
        let customize = NSMenuItem(title: L("Customize View"), action: nil, keyEquivalent: "")
        customize.submenu = WorkspaceContextMenuBuilder.makeCustomizeViewMenu(model: model)
        menu.addItem(customize)
        return menu
    }

    private var topBar: some View {
        HStack(spacing: model.paneGeometry.toolbarSpacing) {
            Color.clear.frame(width: 63, height: 20).padding(.leading, model.paneGeometry.toolbarSideInset)
            Button { model.toggleSessionPopup() } label: {
                // Build 1758: the whole 34 pt capsule (13 pt past icon and name) is the
                // button; it washes 5 % on hover and sits 8 pt before the first tab.
                WorkspaceIdentityLabel(name: model.workspaceName, paneStyle: model.paneStyle)
                    .padding(.horizontal, 13).frame(height: 34)
                    .background(Capsule().fill(theme.foreground.opacity(sessionButtonHovered ? 0.05 : 0)))
                    .contentShape(Capsule())
            }.foregroundStyle(theme.secondary).buttonStyle(.plain).fixedSize().padding(.trailing, -6).accessibilityLabel("Change Session")
                .accessibilityValue(model.workspaceName)
                .onHover { sessionButtonHovered = $0 }
                .resetHoverOnInterruption($sessionButtonHovered)
                .onChange(of: model.showSessionPopup) { _, shown in if shown { sessionButtonHovered = false } }
                .onChange(of: model.showPalette) { _, shown in if shown { sessionButtonHovered = false } }
                .onChange(of: model.windowActive) { _, active in if !active { sessionButtonHovered = false } }
                .shortcutTip(ShortcutTip("Change Session", actionID: "changeSession", fallback: "⌘K", controller: model.shortcutController))
                .overlay { RightClickMenuCatcher { makeWorkspaceHeaderMenu() } }
                .popover(isPresented: Binding(
                    get: { !model.tabStyle.isSidebar && model.showSessionPopup },
                    set: { model.showSessionPopup = $0 }
                ), arrowEdge: .bottom) {
                    WorkspaceSessionPopup(model: model, isPresented: $model.showSessionPopup)
                }
            GeometryReader { viewport in
                NativeTabStrip(selectedID: model.selectedTab, dark: model.dark, tabOrder: displayedTabs.map(\.id),
                               selectionRevealInset: HorizontalTabGeometry.documentInset,
                               edgeFadeWidth: HorizontalTabGeometry.edgeFadeWidth,
                               dragModel: model, contextModel: model, tabStyle: .above, geometryRevision: model.paneGeometryRevision) {
                    HStack(spacing: PaneGeometry.tabSpacing) {
                        ForEach(Array(displayedTabs.enumerated()), id: \.element.id) { index, tab in
                            tabItem(tab, index: index, total: displayedTabs.count, style: .above,
                                    horizontalWidth: HorizontalTabGeometry.width(viewport: viewport.size.width, count: displayedTabs.count, fillAvailableSpace: model.localPreferences.fillAvailableTabSpace))
                                .overlay { tabDropLine(in: model, at: index, of: displayedTabs.count, vertical: false) }
                        }
                    }.background {
                        if displayedTabs.count > 1 { Capsule().fill(theme.horizontalTabTrack).opacity(model.interfaceAppearance.isGlass ? 0.2 : 1)
                            .padding(-HorizontalTabGeometry.trackOutset(style: model.paneStyle, dark: model.dark)) }
                    }.clipShape(Capsule().inset(by: -HorizontalTabGeometry.trackOutset(style: model.paneStyle, dark: model.dark)))
                        .padding(.vertical, 4).padding(.horizontal, HorizontalTabGeometry.documentInset)
                        .animation(layoutAnimation, value: displayedTabs.map(\.id))
                        .overlay(alignment: .topLeading) { tabGhost(style: .above) }
                        .background {
                            GeometryReader { geometry in
                                Color.clear.preference(key: TabStripContentGeometryKey.self,
                                    value: TabStripContentGeometry(width: geometry.size.width))
                            }
                        }
                }
            }.frame(height: model.paneGeometry.tabStripHeight)
            let showsActivity = model.isTabButtonVisible(.activity)
            let showsPalette = model.isTabButtonVisible(.commandPalette)
            let showsNewTab = model.isTabButtonVisible(.newTab)
            if showsActivity || showsPalette || showsNewTab {
                // Build 1758: 32 pt buttons whose centres sit 34 pt apart, the last 23 pt from the edge.
                HStack(spacing: 2) {
                    if showsActivity { activityButton }
                    if showsPalette {
                        ChromeButton("command", "Command Palette", size: 13, hitSize: 32, hover: .circle(diameter: 32, opacity: 0.05),
                                     tip: shortcutTooltip("Command Palette", actionID: "palette", fallback: "⇧⌘P"),
                                     contextMenu: { WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .commandPalette) }) {
                            model.showPalette.toggle()
                        }
                    }
                    if showsNewTab {
                        ChromeButton("plus", "New Tab", size: 13, hitSize: 32, hover: .circle(diameter: 32, opacity: 0.05),
                                     tip: shortcutTooltip("New Tab", actionID: "newTab", fallback: "⌘T"),
                                     contextMenu: { WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .newTab) },
                                     holdMenu: { WorkspaceContextMenuBuilder.makeNewTabHoldMenu(model: model) }) {
                            model.newTab()
                        }
                    }
                }.foregroundStyle(theme.chromeIcon).padding(.trailing, model.paneGeometry.toolbarSideInset - 5)
            } else {
                Color.clear.frame(width: model.paneGeometry.toolbarSideInset, height: 1)
            }
        }
    }

    private var activityButton: some View {
        WorkspaceActivityButton(model: model)
    }

    private var sidebarToggleTheme: TerminalTheme {
        guard model.tabStyle.isSidebar, !model.sidebarVisible, let tab = model.currentTab else { return theme }
        let bounds = model.layoutBounds(viewportSize)
        let cornerPane: TerminalPane?
        if let zoomed = model.zoomed {
            cornerPane = model.panes[zoomed]
        } else {
            let localBounds = NSRect(origin: .zero, size: bounds.size)
            let frames = tab.layout.frames(in: localBounds, leafMinimum: model.minimumPaneSize, gutter: model.paneGeometry.gutter)
            let hitFrame = frames.first { frame in
                let global = frame.rect.offsetBy(dx: bounds.minX, dy: bounds.minY)
                let insets = model.headerChromeInsets(for: global, floating: false)
                return model.tabStyle == .left ? insets.leading > 0 : insets.trailing > 0
            }
            cornerPane = hitFrame.flatMap { model.panes[$0.id] }
        }
        if let pane = cornerPane, let bg = model.chromeProgramBackground(for: pane) {
            return TerminalTheme(dark: TerminalTheme.headerDark(background: bg))
        }
        return theme
    }

    private var sidebarToggle: some View {
        let style = model.tabStyle, revision = model.paneGeometryRevision
        let title = model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar"
        let toggleTheme = sidebarToggleTheme
        return ChromeButton(style == .right ? "sidebar.right" : "sidebar.left", title, size: 13, hitSize: 30,
                            hover: .circle(diameter: 28, opacity: 0.075),
                            tip: shortcutTooltip(title, actionID: "toggleSidebar", fallback: "⌘/"),
                            contextMenu: { WorkspaceContextMenuBuilder.makeSidebarToggleMenu(model: model) }) {
            if model.chromeControlsAdmitted(style: style, revision: revision) { model.toggleSidebar() }
        }
        .foregroundStyle(toggleTheme.chromeIcon)
        .environment(\.chromeHoverForeground, toggleTheme.chromeInk)
    }

    private func sidebarSlotX(slot: Int, side: WorkspaceTabStyle, compact: Bool) -> CGFloat {
        let offsets: [CGFloat] = side == .left
            ? [compact ? 20 : 24, compact ? 50.25 : 54.25, compact ? 80.25 : 84.25]
            : [compact ? 20 : 24, compact ? 49.75 : 53.75, compact ? 79.75 : 83.75]
        let d = offsets[min(max(0, slot), offsets.count - 1)]
        return side == .left ? model.sidebarWidth - d : d
    }

    @ViewBuilder
    private func sidebarToolbarButton(_ button: WorkspaceTabBarButton, style: WorkspaceTabStyle, revision: UInt64) -> some View {
        switch button {
        case .activity:
            WorkspaceActivityButton(model: model, admitted: { model.chromeControlsAdmitted(style: style, revision: revision) })
                .frame(width: 30, height: 26)
        case .commandPalette:
            ChromeButton("command", "Command Palette", size: 13, hitSize: 30, hover: .circle(diameter: 28, opacity: 0.075),
                         tip: shortcutTooltip("Command Palette", actionID: "palette", fallback: "⇧⌘P"),
                         contextMenu: { WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .commandPalette) }) {
                if model.chromeControlsAdmitted(style: style, revision: revision) { model.showPalette.toggle() }
            }
        case .newTab:
            ChromeButton("plus", "New Tab", size: 13, hitSize: 30, hover: .circle(diameter: 28, opacity: 0.075),
                         tip: shortcutTooltip("New Tab", actionID: "newTab", fallback: "⌘T"),
                         contextMenu: { WorkspaceContextMenuBuilder.makeChromeButtonMenu(model: model, button: .newTab) },
                         holdMenu: { WorkspaceContextMenuBuilder.makeNewTabHoldMenu(model: model) }) {
                if model.chromeControlsAdmitted(style: style, revision: revision) { model.newTab() }
            }
            .sidebarChromeFrame("topNewTab")
        }
    }

    private func sidebarTabs(for session: WorkspaceModel, filtering: Bool) -> [WorkspaceTab] {
        let baseTabs = session.controlID == model.controlID ? displayedTabs : session.tabs
        guard filtering else { return baseTabs }
        return baseTabs.filter {
            session.sidebarTabMatchesFilter($0, query: model.sidebarFilterQuery, activityOnly: displayedActivity)
        }
    }

    private func sidebar(revealed: Bool = true) -> some View {
        let style = model.tabStyle, revision = model.paneGeometryRevision
        let compact = model.paneStyle == .compact, centerY = TabSidebarGeometry.controlsY(model.paneStyle)
        let toolbarMode = TabSidebarGeometry.toolbarMode(width: model.sidebarWidth, side: style, style: model.paneStyle)
        let visibleToolbarButtons: [WorkspaceTabBarButton] = [.newTab, .commandPalette, .activity]
            .filter { model.isTabButtonVisible($0) }
        let slotBudget: Int = toolbarMode == .expanded ? 3 : toolbarMode == .overflow ? 2 : 1
        let needsOverflow = visibleToolbarButtons.count > slotBudget
        let directButtons = needsOverflow ? Array(visibleToolbarButtons.prefix(max(0, slotBudget - 1))) : visibleToolbarButtons
        let overflowButtons = needsOverflow ? Array(visibleToolbarButtons.dropFirst(max(0, slotBudget - 1))) : []
        let filtering = model.isSidebarFiltering || displayedActivity
        let rawSessions = sessionStore.sessions.filter { !$0.isClosed }
        let allSessions = (rawSessions.isEmpty ? [model] : rawSessions).filter {
            model.hostFilterIncludes(remoteHostID: $0.remoteHostID, isOnline: true)
        }
        let visibleSessionGroups: [(session: WorkspaceModel, tabs: [WorkspaceTab])] = {
            if filtering {
                return allSessions.compactMap { session in
                    let matched = sidebarTabs(for: session, filtering: true)
                    return matched.isEmpty ? nil : (session, matched)
                }
            }
            let groups = allSessions.map { ($0, sidebarTabs(for: $0, filtering: false)) }
            // A lifted session shows the order it would land in.
            guard let drag = sessionDragging.state, drag.dragging else { return groups }
            let rank = Dictionary(uniqueKeysWithValues: drag.order.enumerated().map { ($1, $0) })
            return groups.enumerated().sorted {
                (rank[$0.element.0.controlID] ?? Int.max, $0.offset) < (rank[$1.element.0.controlID] ?? Int.max, $1.offset)
            }.map(\.element)
        }()
        let priorityGroups: [ActivityPriorityGroup] = {
            guard displayedActivity, model.sidebarActivityGrouping == .priority else { return [] }
            let now = Date()
            var buckets: [ProgramActivityState: [ActivityPriorityGroup.Row]] = [:]
            for group in visibleSessionGroups {
                for tab in group.tabs {
                    guard let activity = group.session.sidebarActivityState(tab) else { continue }
                    buckets[activity.state, default: []].append(.init(session: group.session, tab: tab,
                        detail: TabActivityDetail(session: group.session.workspaceName, age: TabActivityDetail.age(since: activity.since, now: now), state: activity.state)))
                }
            }
            return WorkspaceModel.activityPriorityGroups.compactMap { entry in
                buckets[entry.state].map { ActivityPriorityGroup(state: entry.state, title: entry.title, rows: $0) }
            }
        }()
        let showHostSections = !remoteHosts.hosts.isEmpty
        let hostSections: [(hostKey: String, hostID: UUID?, title: String, isLocal: Bool, groups: [(session: WorkspaceModel, tabs: [WorkspaceTab])])] = {
            guard showHostSections else { return [] }
            var sections: [(hostKey: String, hostID: UUID?, title: String, isLocal: Bool, groups: [(session: WorkspaceModel, tabs: [WorkspaceTab])])] = []
            let localGroups = visibleSessionGroups.filter { $0.session.remoteHostID == nil }
            if !localGroups.isEmpty || (!filtering && model.hostFilterIncludes(remoteHostID: nil, isOnline: true)) {
                sections.append((
                    hostKey: WorkspaceModel.SidebarHostFilter.localHostKey,
                    hostID: nil,
                    title: L("This Mac"),
                    isLocal: true,
                    groups: localGroups
                ))
            }
            for host in remoteHosts.hosts {
                let isOnline = remoteHosts.state(for: host.id).isConnected
                let groupsForHost = visibleSessionGroups.filter { $0.session.remoteHostID == host.id }
                if !groupsForHost.isEmpty || (isOnline && !filtering && model.hostFilterIncludes(remoteHostID: host.id, isOnline: true)) {
                    sections.append((
                        hostKey: host.id.uuidString,
                        hostID: host.id,
                        title: host.displayName,
                        isLocal: false,
                        groups: groupsForHost
                    ))
                }
            }
            return sections
        }()
        // A host reconnecting by hand keeps its section while its sessions are still listed.
        let sectionHostIDs = Set(hostSections.compactMap(\.hostID))
        let unconnectedHosts = remoteHosts.unconnectedHosts.filter {
            !sectionHostIDs.contains($0.id) && model.hostFilterIncludes(remoteHostID: $0.id, isOnline: false)
        }
        let allRenderedSidebarTabIDs = priorityGroups.isEmpty ? visibleSessionGroups.flatMap { group -> [UUID] in
            let hostKey = group.session.remoteHostID?.uuidString ?? WorkspaceModel.SidebarHostFilter.localHostKey
            if showHostSections && model.isHostCollapsed(hostKey) { return [] }
            return model.isSessionCollapsed(group.session.controlID) ? [] : group.tabs.map(\.id)
        } : priorityGroups.flatMap { collapsedActivityGroups.contains($0.title) ? [] : $0.rows.map(\.tab.id) }
        let activeSidebarBranch: SidebarActiveBranch = !priorityGroups.isEmpty
            ? .priorityActivity
            : (filtering && visibleSessionGroups.isEmpty ? .emptyFiltered : .sessions)
        let selectedSidebarTab = (!model.isSessionCollapsed(model.controlID) &&
            allRenderedSidebarTabIDs.contains(where: { $0 == model.selectedTab })) ? model.selectedTab : nil
        return ZStack(alignment: .topLeading) {
            theme.windowSurface.opacity(!model.interfaceAppearance.isGlass && model.interfaceAppearance.tintWithTheme ? 1 : 0)
            // The band above the tab list is title bar.
            TitlebarDragArea().frame(width: model.sidebarWidth, height: TabSidebarGeometry.sectionTop(model.paneStyle))
            NativeTabStrip(selectedID: selectedSidebarTab, dark: model.dark, tabOrder: allRenderedSidebarTabIDs, vertical: true,
                           dragModel: filtering ? nil : model, contextModel: model,
                           tabStyle: style, geometryRevision: model.paneGeometryRevision,
                           activeBranchTag: activeSidebarBranch.rawValue) {
                // Build 1853 swaps the session list and the Activity list in place: the old list
                // fades out, then the new one fades in. The lists overlap while they swap.
                ZStack(alignment: .topLeading) {
                    if !priorityGroups.isEmpty {
                      VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(priorityGroups.enumerated()), id: \.element.title) { groupIndex, group in
                            let collapsed = collapsedActivityGroups.contains(group.title)
                            VStack(alignment: .leading, spacing: 0) {
                                SidebarGroupHeader(
                                    sessionID: group.id, name: L(group.title), isActiveSession: false, collapsed: collapsed,
                                    compact: compact, newTab: {}, collapse: {
                                        if collapsedActivityGroups.contains(group.title) { collapsedActivityGroups.remove(group.title) }
                                        else { collapsedActivityGroups.insert(group.title) }
                                    }, showsNewTab: false, badge: group.state == .blocked ? ActivityGroupBadge.blocked : nil, motion: layoutAnimation)
                                .frame(height: 26)
                                .accessibilityIdentifier("fugue-sidebar-activity-group-" + group.title)
                                SidebarCollapsibleRows(collapsed: collapsed, motion: layoutAnimation) {
                                    VStack(alignment: .leading, spacing: 0) {
                                        ForEach(Array(group.rows.enumerated()), id: \.element.tab.id) { index, row in
                                            tabItem(row.tab, in: row.session, index: index, total: group.rows.count, style: style, activityDetail: row.detail, sidebarBranch: .priorityActivity)
                                        }
                                    }
                                }
                            }
                            // Build 1853: Activity groups sit 6 pt apart like session groups (78 pt per one-row group).
                            .padding(.top, groupIndex > 0 ? SessionDragGeometry.gap : 0)
                        }
                      }.transition(listSwap)
                    } else if filtering && visibleSessionGroups.isEmpty {
                      VStack(alignment: .leading, spacing: 0) {
                        SidebarGroupHeader(
                            sessionID: model.controlID,
                            name: model.workspaceName,
                            isActiveSession: false,
                            collapsed: false,
                            compact: compact,
                            model: model,
                            editing: model.sessionStore.editingSessionID == model.controlID,
                            newTab: {
                                if model.chromeControlsAdmitted(style: style, revision: revision) { model.newTab() }
                            }, collapse: {
                                if model.chromeControlsAdmitted(style: style, revision: revision) {
                                    model.toggleSessionCollapsed(model.controlID); model.restoreTerminalFocus()
                                }
                            }
                        )
                        .frame(height: 26)
                        .background { GeometryReader { geometry in
                            let frame = geometry.frame(in: .named("workspace-tab-document"))
                            Color.clear.preference(key: TabStripContentGeometryKey.self,
                                value: TabStripContentGeometry(
                                    branchTag: SidebarActiveBranch.emptyFiltered.rawValue,
                                    groupHeaderFrame: frame,
                                    sessionHeaderFrames: [model.controlID: frame]
                                ))
                        } }
                        .accessibilityIdentifier("fugue-sidebar-group")
                        Text(L(model.isSidebarFiltering ? "No matching tabs" : "No processes are reporting activity"))
                            .font(.system(size: 12))
                            .foregroundStyle(theme.tertiary)
                            .padding(.horizontal, compact ? 18 : 22)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("fugue-sidebar-filter-empty")
                      }.transition(listSwap)
                    } else {
                      VStack(alignment: .leading, spacing: 0) {
                        if showHostSections {
                            ForEach(Array(hostSections.enumerated()), id: \.element.hostKey) { sectionIndex, section in
                                let hostCollapsed = model.isHostCollapsed(section.hostKey)
                                VStack(alignment: .leading, spacing: 0) {
                                    SidebarHostHeaderView(
                                        hostKey: section.hostKey,
                                        hostID: section.hostID,
                                        title: section.title,
                                        isLocal: section.isLocal,
                                        hasSessions: !section.groups.isEmpty,
                                        collapsed: hostCollapsed,
                                        compact: compact,
                                        theme: theme,
                                        motion: layoutAnimation,
                                        onToggleCollapse: {
                                            if model.chromeControlsAdmitted(style: style, revision: revision) {
                                                model.toggleHostCollapsed(section.hostKey)
                                                model.restoreTerminalFocus()
                                            }
                                        },
                                        onCreateSession: {
                                            if model.chromeControlsAdmitted(style: style, revision: revision) {
                                                if let hostID = section.hostID {
                                                    RemoteHostManager.shared.createSessionOrReconnect(on: hostID)
                                                } else {
                                                    _ = model.createSession()
                                                }
                                            }
                                        }
                                    )
                                    .frame(width: model.sidebarWidth, alignment: .leading)
                                    SidebarCollapsibleRows(collapsed: hostCollapsed, motion: layoutAnimation) {
                                        VStack(alignment: .leading, spacing: 0) {
                                            ForEach(Array(section.groups.enumerated()), id: \.element.session.controlID) { groupIndex, group in
                                                let session = group.session
                                                let isCurrentSession = session.controlID == model.controlID
                                                let sessionCollapsed = model.isSessionCollapsed(session.controlID)
                                                let lifted = sessionDragging.lifted == session.controlID
                                                VStack(alignment: .leading, spacing: 0) {
                                                    SidebarGroupHeader(
                                                        sessionID: session.controlID,
                                                        name: session.workspaceName,
                                                        isActiveSession: isCurrentSession && allSessions.count > 1,
                                                        collapsed: sessionCollapsed,
                                                        compact: compact,
                                                        model: model,
                                                        editing: model.sessionStore.editingSessionID == session.controlID,
                                                        newTab: {
                                                            if model.chromeControlsAdmitted(style: style, revision: revision) {
                                                                model.createTabInSession(session.controlID)
                                                            }
                                                        }, collapse: {
                                                            if model.chromeControlsAdmitted(style: style, revision: revision) {
                                                                model.toggleSessionCollapsed(session.controlID)
                                                                model.restoreTerminalFocus()
                                                            }
                                                        }, lifted: lifted, motion: layoutAnimation,
                                                        remoteHostName: nil
                                                    )
                                                    .frame(height: 26)
                                                    .background { GeometryReader { geometry in
                                                        let frame = geometry.frame(in: .named("workspace-tab-document"))
                                                        Color.clear.preference(key: TabStripContentGeometryKey.self,
                                                            value: TabStripContentGeometry(
                                                                branchTag: SidebarActiveBranch.sessions.rawValue,
                                                                groupHeaderFrame: isCurrentSession ? frame : nil,
                                                                sessionHeaderFrames: [session.controlID: frame]
                                                            ))
                                                    } }
                                                    .accessibilityIdentifier(isCurrentSession ? "fugue-sidebar-group" : "fugue-sidebar-group-\(session.controlID.uuidString)")
                                                    SidebarCollapsibleRows(collapsed: sessionCollapsed, motion: layoutAnimation) {
                                                        VStack(alignment: .leading, spacing: 0) {
                                                            ForEach(Array(group.tabs.enumerated()), id: \.element.id) { index, tab in
                                                                tabItem(tab, in: session, index: index, total: group.tabs.count, style: style, sidebarBranch: .sessions)
                                                                    .overlay { tabDropLine(in: session, at: index, of: group.tabs.count, vertical: true) }
                                                            }
                                                        }
                                                    }
                                                }
                                                .frame(width: model.sidebarWidth, alignment: .leading)
                                                .background { GeometryReader { geometry in
                                                    Color.clear.preference(key: TabStripContentGeometryKey.self,
                                                        value: TabStripContentGeometry(
                                                            branchTag: SidebarActiveBranch.sessions.rawValue,
                                                            sessionGroupFrames: [session.controlID: geometry.frame(in: .named("workspace-tab-document"))]
                                                        ))
                                                } }
                                                .background { if lifted { SessionDragCard(surface: theme.windowSurface, dark: model.dark) } }
                                                .background { TabDropSessionHighlight(drop: sessionStore.tabDrop, session: session.controlID, color: theme.accentSolid) }
                                                .offset(y: lifted ? sessionDragging.state?.offset ?? 0 : 0)
                                                .transaction { if lifted { $0.animation = nil } }
                                                .rotationEffect(.degrees(lifted ? sessionDragging.state?.tilt ?? 0 : 0))
                                                .animation(motionEnabled ? .spring(response: 0.3, dampingFraction: 0.75) : nil, value: sessionDragging.state?.tilt)
                                                .zIndex(lifted ? 1 : 0)
                                                .padding(.top, groupIndex > 0 ? SessionDragGeometry.gap : 0)
                                            }
                                        }
                                    }
                                }
                                .padding(.top, sectionIndex > 0 ? 10 : 0)
                            }
                        } else {
                        ForEach(Array(visibleSessionGroups.enumerated()), id: \.element.session.controlID) { groupIndex, group in
                            let session = group.session
                            let isCurrentSession = session.controlID == model.controlID
                            let sessionCollapsed = model.isSessionCollapsed(session.controlID)
                            let lifted = sessionDragging.lifted == session.controlID
                            VStack(alignment: .leading, spacing: 0) {
                                SidebarGroupHeader(
                                    sessionID: session.controlID,
                                    name: session.workspaceName,
                                    isActiveSession: isCurrentSession && allSessions.count > 1,
                                    collapsed: sessionCollapsed,
                                    compact: compact,
                                    model: model,
                                    editing: model.sessionStore.editingSessionID == session.controlID,
                                    newTab: {
                                        if model.chromeControlsAdmitted(style: style, revision: revision) {
                                            model.createTabInSession(session.controlID)
                                        }
                                    }, collapse: {
                                        if model.chromeControlsAdmitted(style: style, revision: revision) {
                                            model.toggleSessionCollapsed(session.controlID)
                                            model.restoreTerminalFocus()
                                        }
                                    }, lifted: lifted, motion: layoutAnimation,
                                    remoteHostName: session.remoteHostName
                                )
                                .frame(height: 26)
                                .background { GeometryReader { geometry in
                                    let frame = geometry.frame(in: .named("workspace-tab-document"))
                                    Color.clear.preference(key: TabStripContentGeometryKey.self,
                                        value: TabStripContentGeometry(
                                            branchTag: SidebarActiveBranch.sessions.rawValue,
                                            groupHeaderFrame: isCurrentSession ? frame : nil,
                                            sessionHeaderFrames: [session.controlID: frame]
                                        ))
                                } }
                                .accessibilityIdentifier(isCurrentSession ? "fugue-sidebar-group" : "fugue-sidebar-group-\(session.controlID.uuidString)")
                                SidebarCollapsibleRows(collapsed: sessionCollapsed, motion: layoutAnimation) {
                                    VStack(alignment: .leading, spacing: 0) {
                                        ForEach(Array(group.tabs.enumerated()), id: \.element.id) { index, tab in
                                            tabItem(tab, in: session, index: index, total: group.tabs.count, style: style, sidebarBranch: .sessions)
                                                .overlay { tabDropLine(in: session, at: index, of: group.tabs.count, vertical: true) }
                                        }
                                    }
                                }
                            }
                            .frame(width: model.sidebarWidth, alignment: .leading)
                            .background { GeometryReader { geometry in
                                Color.clear.preference(key: TabStripContentGeometryKey.self,
                                    value: TabStripContentGeometry(
                                        branchTag: SidebarActiveBranch.sessions.rawValue,
                                        sessionGroupFrames: [session.controlID: geometry.frame(in: .named("workspace-tab-document"))]
                                    ))
                            } }
                            .background { if lifted { SessionDragCard(surface: theme.windowSurface, dark: model.dark) } }
                            // A tab dragged over this session, from here or another window, would move in.
                            .background { TabDropSessionHighlight(drop: sessionStore.tabDrop, session: session.controlID, color: theme.accentSolid) }
                            .offset(y: lifted ? sessionDragging.state?.offset ?? 0 : 0)
                            .transaction { if lifted { $0.animation = nil } }
                            .rotationEffect(.degrees(lifted ? sessionDragging.state?.tilt ?? 0 : 0))
                            .animation(motionEnabled ? .spring(response: 0.3, dampingFraction: 0.75) : nil, value: sessionDragging.state?.tilt)
                            .zIndex(lifted ? 1 : 0)
                            .padding(.top, groupIndex > 0 ? SessionDragGeometry.gap : 0)
                        }
                        }
                        // A tab held under the list would start a session of its own here.
                        TabDropNewSessionRow(drop: sessionStore.tabDrop, title: L("New Session"), color: theme.accentSolid, width: model.sidebarWidth)
                        if !unconnectedHosts.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(unconnectedHosts) { host in
                                    DisconnectedHostRowView(
                                        host: host,
                                        state: remoteHosts.state(for: host.id),
                                        compact: compact,
                                        theme: theme
                                    )
                                }
                            }
                            .padding(.top, SessionDragGeometry.gap)
                            .frame(width: model.sidebarWidth, alignment: .leading)
                        } else if model.isHostFiltering && visibleSessionGroups.isEmpty {
                            let hostEmptyText: String = {
                                if case .selected(let keys) = model.sidebarHostFilter, keys.isEmpty {
                                    return L("No hosts are selected")
                                }
                                return L("The selected hosts are offline")
                            }()
                            Text(hostEmptyText)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.tertiary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 14)
                                .padding(.top, 24)
                        }
                      }.transition(listSwap)
                    }
                }
                .overlay(alignment: .topLeading) { if let morph = activityMorph ?? pendingActivityMorph { activityMorphRow(morph, style: style) } }
                .onPreferenceChange(SelectedSidebarRowKey.self) { noteSelectedRowFrames($0) }
                .frame(width: model.sidebarWidth, alignment: .topLeading)
                    .opacity(revealed ? 1 : 0)
                    .animation(motionEnabled ? .easeOut(duration: 0.15) : nil, value: revealed)
                    .animation(layoutAnimation, value: allRenderedSidebarTabIDs)
                    .animation(layoutAnimation, value: priorityGroups.isEmpty)
                    .animation(layoutAnimation, value: sessionDragging.state?.order)
                    .overlay(alignment: .topLeading) { tabGhost(style: style) }
                    .background { GeometryReader { geometry in
                        Color.clear.preference(key: TabStripContentGeometryKey.self,
                            value: TabStripContentGeometry(width: geometry.size.width, height: geometry.size.height))
                    } }
            }.padding(.top, TabSidebarGeometry.sectionTop(model.paneStyle)).padding(.bottom, 44)
            ForEach(Array(directButtons.enumerated()), id: \.element) { slot, button in
                sidebarToolbarButton(button, style: style, revision: revision)
                    .foregroundStyle(theme.chromeIcon)
                    .position(x: sidebarSlotX(slot: slot, side: style, compact: compact), y: centerY)
            }
            if !overflowButtons.isEmpty {
                Menu {
                    if overflowButtons.contains(.activity) {
                        Button("Activity") { if model.chromeControlsAdmitted(style: style, revision: revision) { model.toggleActivity() } }
                    }
                    if overflowButtons.contains(.commandPalette) {
                        Button("Command palette") { if model.chromeControlsAdmitted(style: style, revision: revision) { model.showPalette = true } }
                    }
                    if overflowButtons.contains(.newTab) {
                        Button("New tab") { if model.chromeControlsAdmitted(style: style, revision: revision) { model.newTab() } }
                    }
                } label: { Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 30, height: 26) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Sidebar actions")
                    .popover(isPresented: Binding(get: { !model.tabStyle.isSidebar && model.showActivity }, set: { model.showActivity = $0 }), arrowEdge: .bottom) { WorkspaceActivityView(model: model) }
                    .position(x: sidebarSlotX(slot: directButtons.count, side: style, compact: compact), y: centerY)
            }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                SidebarFooterView(model: model, style: style, revision: revision)
            }
        }.frame(width: model.sidebarWidth)
            .opacity(revealed ? 1 : 0)
            .animation(motionEnabled ? .easeOut(duration: 0.15) : nil, value: revealed)
            .onChange(of: model.sidebarActivitySwapFrom) { _, from in if let from { startActivityMorph(toActivity: !from) } }
            .overlay(alignment: style == .left ? .trailing : .leading) {
                SidebarResizeHandle(model: model).frame(width: 6)
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Sidebar Tabs")
    }

    /// Build 1853 (60 fps): Show Activity keeps the selected row and glides it to its place in
    /// the other list over ~0.25 s, growing or shrinking between one and two lines, while the
    /// other rows and the headers cross-fade (`listSwap`).
    private static let activityGlide = Animation.timingCurve(0.25, 0.46, 0.45, 0.94, duration: 0.25)
    /// The Activity mode the sidebar list draws: the previous one for the turn after a toggle.
    private var displayedActivity: Bool {
        motionEnabled ? (model.sidebarActivitySwapFrom ?? model.sidebarShowsActivity) : model.sidebarShowsActivity
    }
    /// The glide about to start, during the turn the old list is still drawn.
    private var pendingActivityMorph: SidebarActivityMorph? {
        guard motionEnabled, model.tabStyle.isSidebar, let from = model.sidebarActivitySwapFrom, let selected = model.selectedTab,
              let frame = selectedRowFrames[from], selectedTabListed(inActivity: !from), selectedTabListed(inActivity: from) else { return nil }
        return SidebarActivityMorph(tab: selected, toActivity: !from, from: frame)
    }
    private func noteSelectedRowFrames(_ frames: [Bool: CGRect]) {
        let current = displayedActivity
        var next = selectedRowFrames
        for (list, frame) in frames { next[list] = frame }
        if frames[current] == nil { next[current] = nil }
        if next != selectedRowFrames { selectedRowFrames = next }
        if var morph = activityMorph, let target = frames[morph.toActivity], morph.target != target {
            morph.target = target; activityMorph = morph
        }
    }
    /// Whether the selected tab has a row in the session list (false) or the Activity list (true).
    private func selectedTabListed(inActivity activity: Bool) -> Bool {
        guard let tab = model.tabs.first(where: { $0.id == model.selectedTab }) else { return false }
        if !model.sidebarTabMatchesFilter(tab, query: model.sidebarFilterQuery, activityOnly: activity) { return false }
        if activity { return model.sidebarActivityGrouping == .session || model.sidebarActivityState(tab) != nil }
        return !model.isSessionCollapsed(model.controlID)
    }
    private func startActivityMorph(toActivity: Bool) {
        guard motionEnabled, model.tabStyle.isSidebar, model.sidebarVisible, let selected = model.selectedTab,
              let from = selectedRowFrames[!toActivity], selectedTabListed(inActivity: toActivity),
              selectedTabListed(inActivity: !toActivity) else {
            activityMorph = nil; return
        }
        let morph = SidebarActivityMorph(tab: selected, toActivity: toActivity, from: from)
        var instant = Transaction(); instant.disablesAnimations = true
        withTransaction(instant) { activityMorph = morph }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
            guard activityMorph?.token == morph.token else { return }
            withTransaction(instant) { activityMorph = nil }
        }
    }
    @ViewBuilder private func activityMorphRow(_ morph: SidebarActivityMorph, style: WorkspaceTabStyle) -> some View {
        if let tab = model.tabs.first(where: { $0.id == morph.tab }) {
            let detail: TabActivityDetail? = morph.toActivity && model.sidebarActivityGrouping == .priority
                ? model.sidebarActivityState(tab).map { TabActivityDetail(session: model.workspaceName, age: TabActivityDetail.age(since: $0.since), state: $0.state) }
                : nil
            SidebarRowGlide(from: morph.from, target: morph.target, animation: Self.activityGlide) { height in
                tabItem(tab, in: model, index: 0, total: 1, style: style, activityDetail: detail, morphOverlayHeight: height)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Where a dragged tab would land among a session's tabs: a line before row `index`, or after the last row.
    private func tabDropLine(in session: WorkspaceModel, at index: Int, of total: Int, vertical: Bool) -> some View {
        TabDropLine(drop: sessionStore.tabDrop, session: session.controlID, index: index, total: total, vertical: vertical, color: theme.accentSolid)
    }
    @ViewBuilder private func tabItem(_ tab: WorkspaceTab, in session: WorkspaceModel? = nil, index: Int, total: Int, style: WorkspaceTabStyle, horizontalWidth: CGFloat = PaneGeometry.tabWidth, activityDetail: TabActivityDetail? = nil, morphOverlayHeight: CGFloat? = nil, sidebarBranch: SidebarActiveBranch? = nil) -> some View {
        let owner = session ?? model
        let isCurrentSession = owner.controlID == model.controlID
        if let pane = owner.panes[tab.focused] {
            let revision = model.paneGeometryRevision
            let selected = isCurrentSession && model.selectedTab == tab.id
            let hintNumber = (isCurrentSession && shortcutHints.showsHints) ? TabShortcutHintMonitor.shortcutNumber(for: index, total: total) : nil
            TabPill(pane: pane, statusPane: owner.tabStatusPane(tab) ?? pane, label: tab.label, count: tab.paneIDs.count,
                    selected: selected, dark: model.dark, unseenPane: owner.tabUnseenPane(tab),
                    iconPanes: owner.iconPaneIDs(for: tab).compactMap { owner.panes[$0] }, iconAnimation: layoutAnimation, iconPreferences: model.tabIcons,
                    paneStyle: model.paneStyle, sidebar: style.isSidebar, sidebarWidth: model.sidebarWidth, sidebarTextSize: model.sidebarTextSize, horizontalWidth: horizontalWidth, tabID: tab.id,
                    muted: owner.isTabMuted(tab.id),
                    shortcutHint: hintNumber,
                    activityDetail: activityDetail,
                    bouncesTabIcons: model.bouncesTabIcons && motionEnabled,
                    suppressHover: tabDragging.presentation?.dragging == true || morphOverlayHeight != nil,
                    pointerOnRow: tabDragging.hoveredTab == tab.id,
                    rowHeightOverride: morphOverlayHeight,
                    sidebarBranch: sidebarBranch,
                    showsDivider: !style.isSidebar && HorizontalTabGeometry.divider(after: tab.id, order: displayedTabs.map(\.id), selected: model.selectedTab,
                        hovered: tabDragging.presentation?.dragging == true ? nil : tabDragging.hoveredTab),
                    select: {
                        guard model.tabControlsAdmitted(style: style, revision: revision) else { return }
                        if isCurrentSession {
                            model.selectTab(tab.id)
                        } else {
                            model.selectTabInSession(sessionID: owner.controlID, tabID: tab.id)
                        }
                    },
                    close: {
                        if model.tabControlsAdmitted(style: style, revision: revision) {
                            model.requestCloseTab(tab.id)
                        }
                    })
                .id(tab.id).accessibilityIdentifier("fugue-tab-" + tab.id.uuidString)
                .frame(width: style.isSidebar ? model.sidebarWidth : nil)
                .background { if morphOverlayHeight == nil { GeometryReader { geometry in
                    let bounds = geometry.frame(in: .named("workspace-tab-document"))
                    let frame = style.isSidebar ? bounds.insetBy(dx: TabSidebarGeometry.rowInset, dy: 0) : bounds
                    Color.clear.preference(key: TabStripContentGeometryKey.self,
                        value: TabStripContentGeometry(
                            branchTag: sidebarBranch?.rawValue ?? 0,
                            selectedID: selected ? tab.id : nil,
                            selectedFrame: selected ? frame : nil,
                            tabFrames: [tab.id: frame],
                            tabSessionIDs: [tab.id: owner.controlID]
                        ))
                    .preference(key: SelectedSidebarRowKey.self,
                                value: selected && style.isSidebar ? [sidebarBranch == .priorityActivity || (sidebarBranch == .sessions && displayedActivity): bounds] : [:])
                } } }
                .opacity(liftedTab == tab.id ? 0 : 1)
                .opacity(morphOverlayHeight == nil && (activityMorph ?? pendingActivityMorph)?.tab == tab.id ? 0 : 1)
                .accessibilityHidden(liftedTab == tab.id)
                .zIndex(selected ? 1 : 0)
        }
    }

    /// The tab being dragged, whose row the strip leaves empty.
    private var liftedTab: UUID? { tabDragging.presentation.flatMap { $0.dragging ? $0.tab : nil } }

    @ViewBuilder private func tabGhost(style: WorkspaceTabStyle) -> some View {
        if let state = tabDragging.presentation, state.dragging, let frame = state.ghostFrame, state.style == style,
           let tab = model.tabs.first(where: { $0.id == state.tab }), let pane = model.panes[tab.focused] {
            TabPill(pane: pane, statusPane: model.tabStatusPane(tab) ?? pane, label: tab.label, count: tab.paneIDs.count, selected: true, dark: model.dark,
                    iconPanes: model.iconPaneIDs(for: tab).compactMap { model.panes[$0] }, iconAnimation: layoutAnimation, iconPreferences: model.tabIcons,
                    paneStyle: model.paneStyle, sidebar: style.isSidebar, sidebarWidth: model.sidebarWidth, sidebarTextSize: model.sidebarTextSize, horizontalWidth: frame.width, select: {}, close: {})
                .frame(width: frame.width, height: frame.height)
                .shadow(color: .black.opacity(0.12), radius: 5, x: 0, y: 1)
                .position(x: frame.midX, y: frame.midY)
                .animation(layoutAnimation, value: state.settling)
                .transaction { if !state.settling { $0.animation = nil; $0.disablesAnimations = true } }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func card(_ pane: TerminalPane, corners: RectangleCornerRadii, chrome: PaneHeaderChromeInsets, size: NSSize) -> some View {
        PaneCard(pane: pane, workspace: model, paneDragging: model.paneDragging,
                 corners: corners, chrome: chrome, layoutSize: size,
                 focused: model.currentTab?.focused == pane.id, fontSize: model.fontSize, dark: model.dark,
                 zoomed: model.zoomed == pane.id,
                 canZoom: model.canZoom(pane.id),
                 canClose: model.canClosePaneControl(pane.id),
                 canSplitColumns: model.canSplit(.columns, pane: pane.id, size: viewportSize),
                 canSplitRows: model.canSplit(.rows, pane: pane.id, size: viewportSize),
                 floating: model.floatingGroup(for: pane.id) != nil,
                 canFloat: model.canToggleFloating(pane.id),
                 floatingGroupID: model.floatingGroup(for: pane.id)?.id,
                 moveFloating: model.floatingGroup(for: pane.id).map { group in
                     { movement in immediateLayout { model.adjustFloating(group.id, movement: movement, resizing: false) } }
                 },
                 presentation: PanePresentation(focused: model.currentTab?.focused == pane.id,
                    windowActive: model.windowActive, fade: model.inactivePaneFade,
                    fadeInactiveWindows: model.fadeInactiveWindows, dark: model.dark, paneStyle: model.paneStyle,
                    floating: model.floatingGroup(for: pane.id) != nil, interface: model.interfaceAppearance),
                 focus: { model.focus(pane.id) },
                 split: { model.splitPaneFromControl($0, pane: pane.id) }, float: { model.toggleFloating(pane.id) },
                 zoom: { model.zoom(pane.id) }, close: { model.requestClose(.pane(pane.id)) { model.closePaneFromControl(pane.id) } },
                 reset: { model.resetPaneFromControl(pane.id) })
    }
    /// Keep each terminal's grid while the window animates pane frames and resize it once
    /// the motion ends; an immediate (unanimated) change resizes at once.
    private func holdTerminalGrids(during transaction: inout Transaction) {
        guard transaction.animation != nil, !transaction.disablesAnimations else { return }
        let hold = model.terminalGridHold, generation = hold.begin()
        // Logically complete: the motion has visibly settled; the spring's sub-point tail can run on.
        transaction.addAnimationCompletion(criteria: .logicallyComplete) { hold.end(generation) }
    }
    private func immediateLayout<T>(_ action: () -> T) -> T {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return withTransaction(transaction, action)
    }

    private func canvasSnapshot(_ tab: WorkspaceTab, bounds: NSRect) -> WorkspaceCanvasSnapshot {
        var snapshot = WorkspaceCanvasSnapshot()
        let origin = model.layoutBounds(viewportSize).origin
        func append(_ node: PaneLayout, bounds: NSRect, groupID: UUID?, layer: Double) {
            let floating = groupID != nil
            let minimum = floating ? model.minimumFloatingPaneSize : model.minimumPaneSize
            let geometry = floating ? model.floatingPaneGeometry : model.paneGeometry
            snapshot.panes += node.frames(in: bounds, leafMinimum: minimum, gutter: geometry.gutter).compactMap { frame in
                let corners = floating ? FloatingGeometry.corners(for: frame.rect, in: bounds) : RectangleCornerRadii(
                    topLeading: geometry.cornerRadius, bottomLeading: geometry.cornerRadius,
                    bottomTrailing: geometry.cornerRadius, topTrailing: geometry.cornerRadius)
                let global = frame.rect.offsetBy(dx: origin.x, dy: origin.y)
                return model.panes[frame.id].map { PresentedPaneFrame(pane: $0, rect: frame.rect, layer: layer + 1, corners: corners,
                    chrome: model.headerChromeInsets(for: global, floating: floating)) }
            }
            snapshot.dividers += node.dividerFrames(in: bounds, leafMinimum: minimum, gutter: geometry.gutter).map {
                PresentedDividerFrame(geometry: $0, groupID: groupID, layer: layer + 1.5)
            }
        }
        append(tab.layout, bounds: bounds, groupID: nil, layer: 0)
        for (index, group) in tab.floating.enumerated() where !group.minimized {
            let rect = model.floatingFrame(group, size: viewportSize).offsetBy(dx: -origin.x, dy: -origin.y)
            let layer = group.layout.panes.contains(tab.focused) ? Double(tab.floating.count * 3 + 10) : Double(index * 3 + 2)
            snapshot.floating.append(PresentedFloatingFrame(group: group, rect: rect, layer: layer))
            append(group.layout, bounds: rect, groupID: group.id, layer: layer)
        }
        if let zoomed = model.zoomed, snapshot.panes.contains(where: { $0.id == zoomed }) {
            // Keep the pane in its existing stacking layer while its geometry changes.
            // Siblings keep their native rendering lifetime. Removing them here
            // makes SwiftUI synchronously snapshot their disappearing render layers.
            snapshot.panes = snapshot.panes.map {
                $0.id == zoomed ? PresentedPaneFrame(pane: $0.pane, rect: bounds, layer: $0.layer,
                    corners: model.floatingGroup(for: $0.id) == nil ? $0.corners : FloatingGeometry.corners(for: bounds, in: bounds),
                    chrome: model.headerChromeInsets(for: model.layoutBounds(viewportSize), floating: model.floatingGroup(for: $0.id) != nil)) : $0
            }
            snapshot.dividers = []
            // Keep a floating group's native glass alive while its frame zooms.
            // Replacing it with a pane-local host loses the shared backdrop.
            snapshot.floating=snapshot.floating.map{
                $0.group.layout.panes.contains(zoomed) ? PresentedFloatingFrame(group:$0.group,rect:bounds,layer:$0.layer):$0
            }
        }
        return snapshot
    }

    @ViewBuilder
    private func canvas(_ tab: WorkspaceTab) -> some View {
        GeometryReader { geometry in
            let bounds = NSRect(origin: .zero, size: geometry.size)
            let snapshot = canvasSnapshot(tab, bounds: bounds)
            let motionIdentity = WorkspaceMotionIdentity(layout: tab.layout,
                floatingIDs: tab.floating.filter { !$0.minimized }.map(\.id), floatingLayouts: tab.floating.filter { !$0.minimized }.map(\.layout), zoomed: model.zoomed)
            ZStack(alignment: .topLeading) {
                    ForEach(snapshot.floating) { frame in
                        let zoomedInGroup=model.zoomed.map{frame.group.layout.panes.contains($0)} ?? false
                        ZStack {
                            if model.interfaceAppearance.isGlass {
                                WorkspaceFloatingMaterialSurface(appearance:model.interfaceAppearance,dark:model.dark,tint:theme.colors.background,
                                    panes:snapshot.panes.filter{frame.group.layout.panes.contains($0.id) && (!zoomedInGroup || model.zoomed==$0.id)}.map{paneFrame in
                                        FloatingMaterialPane(id:paneFrame.id,rect:paneFrame.rect.offsetBy(dx:-frame.rect.minX,dy:-frame.rect.minY),corners:paneFrame.corners,focused:tab.focused==paneFrame.id,terminal:paneFrame.pane)
                                    },animationStyle:model.animationStyle)
                            } else { RoundedRectangle(cornerRadius:10).fill(theme.background) }
                        }
                            .modifier(FloatingBackdropShadow(native:model.interfaceAppearance.isGlass))
                            .frame(width: frame.rect.width, height: frame.rect.height)
                            .position(x: frame.rect.midX, y: frame.rect.midY)
                            .zIndex(frame.layer).allowsHitTesting(false)
                            // A docking pane drops to the docked layer at once; a backdrop fading out
                            // above it hid the pane's content for the fade. The pane paints its own surface.
                            .transition(.asymmetric(insertion: .opacity, removal: .identity))
                            .modifier(ZoomSiblingAppearance(hidden:model.zoomed != nil && !zoomedInGroup,
                                animation:layoutAnimation,rect:frame.rect,bounds:bounds))
                    }
                    ForEach(snapshot.panes) { frame in
                        card(frame.pane, corners: frame.corners, chrome: frame.chrome, size: frame.rect.size)
                            .geometryGroup()
                            .frame(width: frame.rect.width, height: frame.rect.height)
                            .position(x: frame.rect.midX, y: frame.rect.midY)
                            .zIndex(frame.layer)
                            .transition(paneTransition(frame.rect, in: bounds))
                            .modifier(ZoomSiblingAppearance(hidden: model.zoomed != nil && model.zoomed != frame.id,
                                animation: layoutAnimation, rect: frame.rect, bounds: bounds))
                    }
                ForEach(snapshot.dividers) { frame in
                    let divider = frame.geometry
                    DividerHandle(axis: divider.axis, groupID: frame.groupID, paneStyle: model.paneStyle,
                                  geometryRevision: model.paneGeometryRevision, onDrag: { [revision = model.paneGeometryRevision] movement in
                        guard model.paneGeometryRevision == revision else { return 0 }
                        return immediateLayout {
                            model.moveDivider(divider.id, movement: movement, available: divider.available, limits: divider.limits)
                        }
                    })  // Build 1758: double-clicking a divider does nothing.
                    .frame(width: divider.axis == .columns ? max(8, divider.rect.width) : divider.rect.width,
                           height: divider.axis == .rows ? max(8, divider.rect.height) : divider.rect.height)
                    .position(x: divider.rect.midX, y: divider.rect.midY)
                    .zIndex(frame.layer)
                }
                ForEach(snapshot.floating.filter{_ in model.zoomed == nil}) { frame in
                    ForEach(FloatingResizeEdge.allCases, id: \.self) { edge in
                        let handleRect = edge.handleFrame(for: frame.rect)
                        FloatingPointerHandle(resizeEdge: edge, groupID: frame.id, focus: {
                            model.focus(frame.group.layout.panes.contains(tab.focused) ? tab.focused : frame.group.layout.panes[0])
                        }, presentationEligible: { [revision = model.paneGeometryRevision] in model.paneGeometryRevision == revision },
                           paneStyle: model.paneStyle, geometryRevision: model.paneGeometryRevision, drag: { movement in
                            immediateLayout { model.adjustFloating(frame.id, movement: movement, resizeEdge: edge) }
                        }).frame(width: handleRect.width, height: handleRect.height)
                            .position(x: handleRect.midX, y: handleRect.midY)
                            .zIndex(frame.layer + 2)
                    }
                }
                let minimizedGroups = tab.floating.filter(\.minimized)
                if !minimizedGroups.isEmpty, model.zoomed == nil {
                    FloatingTaskbar(items: minimizedGroups.map { group in
                        let ids = Set(group.layout.panes)
                        let ordered = (tab.iconPaneIDs(limit: 5) + group.layout.panes).filter(ids.contains)
                        var seen = Set<UUID>()
                        return FloatingTaskbar.Item(id: group.id, panes: ordered.filter { seen.insert($0).inserted }.compactMap { model.panes[$0] })
                    }, dark: model.dark, glass: model.interfaceAppearance.isGlass,
                       shortcut: model.shortcutController?.sequence(for: "minimizeFloating").map(\.label).joined(separator: " ") ?? "⌥⌘M") { id in
                        withAnimation(layoutAnimation) { model.restoreFloatingGroup(id, focus: true) }
                    }
                    .frame(width: bounds.width, height: bounds.height, alignment: .bottomTrailing)
                    .zIndex(Double(tab.floating.count * 3 + 20))
                }
                if model.paneBehavior.highlightActivePane,
                   let activeFrame = snapshot.panes.first(where: { $0.id == (model.zoomed ?? tab.focused) }) {
                    let highlightStroke = model.paneBehavior.resolvedColor(theme: theme, dark: model.dark)
                    let effectiveOpacity = model.paneBehavior.highlightOpacity * (model.windowActive ? 1.0 : 0.45)
                    let transitionMode = motionEnabled ? model.paneBehavior.highlightAnimation : .off
                    Group {
                        if transitionMode == .fade {
                            UnevenRoundedRectangle(cornerRadii: activeFrame.corners, style: .continuous)
                                .strokeBorder(highlightStroke.opacity(effectiveOpacity), lineWidth: 2)
                                .frame(width: activeFrame.rect.width, height: activeFrame.rect.height)
                                .position(x: activeFrame.rect.midX, y: activeFrame.rect.midY)
                                .id(activeFrame.id)
                                .transition(.opacity)
                        } else {
                            UnevenRoundedRectangle(cornerRadii: activeFrame.corners, style: .continuous)
                                .strokeBorder(highlightStroke.opacity(effectiveOpacity), lineWidth: 2)
                                .frame(width: activeFrame.rect.width, height: activeFrame.rect.height)
                                .position(x: activeFrame.rect.midX, y: activeFrame.rect.midY)
                                .transaction { tx in
                                    if transitionMode == .off {
                                        tx.animation = nil
                                        tx.disablesAnimations = true
                                    }
                                }
                                .animation(
                                    transitionMode == .move ? .spring(response: 0.22, dampingFraction: 0.86) : nil,
                                    value: activeFrame.rect
                                )
                        }
                    }
                    .animation(transitionMode == .fade ? .easeInOut(duration: 0.16) : nil, value: activeFrame.id)
                    .zIndex(activeFrame.layer + 1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                PaneDropPreviewView(controller: model.paneDragging,
                    origin: model.layoutBounds(viewportSize).origin)
                    .zIndex(1.75)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background {
                    if model.paneStyle == .compact && model.interfaceAppearance.isGlass {
                        WorkspaceMaterialSurface(appearance:model.interfaceAppearance,role:.compactSheet,dark:model.dark,
                            tint:theme.colors.background,paneStyle:.compact).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .transaction(value: motionIdentity) { holdTerminalGrids(during: &$0) }
                .animation(layoutAnimation, value: motionIdentity)
        }
    }


}

enum ActivityGroupBadge {
    static let blocked = Color(red: 183 / 255, green: 80 / 255, blue: 86 / 255)
}

enum SidebarGroupHeaderGeometry {
    /// New Tab and Collapse (22 pt each, 2 pt apart) plus the header's 14 pt trailing inset.
    static let trailingControlsWidth: CGFloat = 60
}

/// Build 1853, recorded at 60 fps on a two-tab session: collapsing fades the rows out
/// while they rise about 6 pt; expanding fades them in as they slide down from about
/// 14 pt above. Sessions below follow the rows' height. Everything runs on the
/// workspace spring; the fade runs a little faster, as observed.
///
/// The sidebar is hosted in its own NSHostingView, whose content is replaced on every
/// update; insertion and removal transitions do not run there, so the rows stay in
/// the hierarchy while they animate and leave once the collapse has finished.
struct SidebarCollapsibleRows<Content: View>: View {
    static var collapseRise: CGFloat { 6 }
    static var expandDrop: CGFloat { 14 }
    let collapsed: Bool
    let motion: Animation?
    @ViewBuilder let content: () -> Content
    @State private var present: Bool
    @State private var revealed: Bool
    @State private var height: CGFloat = 0
    init(collapsed: Bool, motion: Animation?, @ViewBuilder content: @escaping () -> Content) {
        self.collapsed = collapsed; self.motion = motion; self.content = content
        _present = State(initialValue: !collapsed); _revealed = State(initialValue: !collapsed)
    }
    var body: some View {
        Group {
            if present {
                let settled = revealed && !collapsed
                content()
                    .fixedSize(horizontal: false, vertical: true)
                    .background { GeometryReader { geometry in
                        Color.clear.onAppear { height = geometry.size.height }
                            .onChange(of: geometry.size.height) { _, value in height = value }
                    } }
                    .opacity(revealed ? 1 : 0)
                    // The pane fades faster than it slides: ~105 ms in, ~170 ms out.
                    .animation(motion == nil ? nil : .easeOut(duration: 0.15), value: revealed)
                    .offset(y: revealed ? 0 : -(collapsed ? Self.collapseRise : Self.expandDrop))
                    .frame(height: settled ? nil : (revealed ? height : 0), alignment: .top)
                    .allowsHitTesting(!collapsed)
                    .accessibilityHidden(collapsed)
            }
        }
        .onChange(of: collapsed) { _, collapsed in
            guard let motion else { present = !collapsed; revealed = !collapsed; return }
            if collapsed {
                withAnimation(motion, completionCriteria: .logicallyComplete) { revealed = false } completion: {
                    if self.collapsed { present = false }
                }
            } else {
                present = true
                DispatchQueue.main.async {
                    guard !self.collapsed else { return }
                    withAnimation(motion) { revealed = true }
                }
            }
        }
    }
}

/// Keep the sidebar anchored at the window edge while the pane canvas expands or
/// contracts over it: the sidebar clips to the revealed width and fades in/out in place
/// so no toolbar icons or tab labels ever slide across the traffic lights.
private struct SidebarCollapsibleColumn<Content: View>: View {
    let visible: Bool
    let width: CGFloat
    let edge: HorizontalEdge
    let motion: Animation?
    @ViewBuilder let content: (_ revealed: Bool) -> Content
    @State private var present: Bool
    @State private var revealed: Bool

    init(visible: Bool, width: CGFloat, edge: HorizontalEdge, motion: Animation?, @ViewBuilder content: @escaping (_ revealed: Bool) -> Content) {
        self.visible = visible
        self.width = width
        self.edge = edge
        self.motion = motion
        self.content = content
        _present = State(initialValue: visible)
        _revealed = State(initialValue: visible)
    }

    var body: some View {
        let active = visible || (present && motion != nil)
        let effectiveRevealed = motion == nil ? visible : (visible && revealed)
        Group {
            if active {
                content(effectiveRevealed)
                    .frame(width: visible ? width : 0, alignment: edge == .leading ? .leading : .trailing)
                    .clipped()
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                    // Inserted inside the animated show: the default opacity transition faded it in.
                    .transition(.identity)
            }
        }
        .onChange(of: visible) { _, isVisible in
            guard let motion else {
                present = isVisible
                revealed = isVisible
                return
            }
            if isVisible {
                // Build 1853 (60 fps): the shown sidebar is complete in the first frame it
                // appears, rows included; the canvas slides off it. Fading the content in from
                // the next run-loop turn left the opened column blank for 100–150 ms.
                var instant = Transaction(); instant.disablesAnimations = true
                withTransaction(instant) { present = true; revealed = true }
            } else {
                withAnimation(motion, completionCriteria: .logicallyComplete) {
                    revealed = false
                } completion: {
                    if !self.visible { present = false }
                }
            }
        }
    }
}

private struct SidebarGroupHeader: View {
    let sessionID: UUID
    let name: String
    let isActiveSession: Bool
    let collapsed: Bool
    let compact: Bool
    var model: WorkspaceModel? = nil
    var editing = false
    let newTab: () -> Void
    let collapse: () -> Void
    var showsNewTab = true
    /// Being dragged: the lifted header shows no hover controls.
    var lifted = false
    /// Build 1853 marks the Activity list's Blocked group with a small red dot after its name.
    var badge: Color? = nil
    /// The workspace motion, for the chevron's quarter turn.
    var motion: Animation? = nil
    /// Non-nil when this session is hosted on a remote Fugue server.
    var remoteHostName: String? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @Environment(\.workspaceWindowActive) private var windowActive
    @State private var hovering = false

    private func beginEditing() {
        model?.beginInlineSessionRename(sessionID)
    }

    var body: some View {
        let theme = TerminalTheme(dark: colorScheme == .dark, theme: selectedTheme, interface: interfaceAppearance)
        HStack(spacing: 2) {
            if editing, let model {
                AppKitQueryField(
                    text: model.sessionStore.editingSessionDraft,
                    onTextChange: { model.sessionStore.editingSessionDraft = $0 },
                    dark: colorScheme == .dark,
                    font: .systemFont(ofSize: 11, weight: .medium),
                    placeholder: "Session name",
                    placeholderStyle: .foregroundAlpha(0.45),
                    accessibilityLabel: "Session name",
                    accessibilityIdentifier: "fugue-sidebar-group-rename-field",
                    initialFocus: .onRequestSelectingAll { model.consumeInlineSessionRenameFocusRequest(for: sessionID) },
                    preserveTextWhileFocused: true,
                    resetTextWhenInactive: false,
                    commitMarkedTextOnEndEditing: true,
                    guardNewlineOnMarkedText: true,
                    discardMarkedTextOnCancel: true,
                    active: { !model.isClosed && model.tabStyle.isSidebar && model.sidebarVisible && model.sessionStore.editingSessionID == sessionID },
                    register: { field in
                        if model.sidebarSessionRenameField !== field {
                            model.sidebarSessionRenameField = field
                        }
                    },
                    unregister: { field in
                        if model.sidebarSessionRenameField === field {
                            model.sidebarSessionRenameField = nil
                        }
                    },
                    onSubmit: { model.commitInlineSessionRename(restoringTerminalFocus: true) },
                    onCancel: { model.cancelInlineSessionRename(restoringTerminalFocus: true) },
                    onEndEditing: {
                        if model.sessionStore.editingSessionID == sessionID {
                            model.commitInlineSessionRename(restoringTerminalFocus: false)
                        }
                        if model.windowActive {
                            DispatchQueue.main.async {
                                guard model.windowActive else { return }
                                model.restoreTerminalFocusIfUnfocused()
                            }
                        }
                    }
                )
                .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 18)
                .padding(.leading, 12)
                .accessibilityIdentifier("fugue-sidebar-group-rename-field")
            } else {
                // Build 1758: session names are 11 pt medium at half the theme foreground.
                HStack(spacing: 4) {
                    if let remoteHostName, !remoteHostName.isEmpty {
                        Image(systemName: "network")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.42))
                            .accessibilityHidden(true)
                    }
                    Text(name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.foreground.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let remoteHostName, !remoteHostName.isEmpty {
                        Text(remoteHostName)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(theme.foreground.opacity(0.45))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(theme.foreground.opacity(0.06), in: Capsule())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let badge { Circle().fill(badge).frame(width: 4, height: 4).accessibilityHidden(true) }
                }
                .padding(.leading, 12)
            }
            Spacer(minLength: 0)
            let controlsVisible = hovering && !editing && !lifted && windowActive
            HStack(spacing: 2) {
                // Build 1758 (pixel-matched): plus.circle 13 pt regular, chevron 11 pt semibold.
                if showsNewTab { ChromeButton("plus.circle", "New Tab", size: SidebarGroupHeaderGlyph.newTabSize, weight: SidebarGroupHeaderGlyph.newTabWeight, hitSize: 22, hover: .plain, tipEnabled: controlsVisible, action: newTab) }
                ChromeButton("chevron.right", collapsed ? "Expand Session" : "Collapse Session", size: SidebarGroupHeaderGlyph.chevronSize, weight: SidebarGroupHeaderGlyph.chevronWeight, hitSize: 22, hover: .plain, tipEnabled: controlsVisible, rotation: collapsed ? 0 : 90, action: collapse)
                    .animation(motion, value: collapsed)
            }.opacity(controlsVisible ? 1 : 0).allowsHitTesting(controlsVisible).accessibilityHidden(!controlsVisible)
        }.foregroundStyle(theme.foreground.opacity(0.5)).padding(.trailing, 4).frame(height: 25).offset(y: -2)
            .padding(.leading, compact ? 8 : 10).padding(.trailing, 10).padding(.bottom, 1)
            .contentShape(Rectangle()).onHover { hovering = $0 }
            .resetHoverOnInterruption($hovering)
            .onChange(of: editing) { _, isEditing in if isEditing { hovering = false } }
            .onChange(of: lifted) { _, isLifted in if isLifted { hovering = false } }
            .onChange(of: windowActive) { _, active in if !active { hovering = false } }
            // Baseline: clicking the session name collapses or expands it. The sidebar's
            // press monitor handles this (and drags) whenever sessions can be reordered;
            // this covers the filtered and Activity lists.
            .gesture(TapGesture().onEnded {
                guard !editing else { return }
                collapse()
            }, including: editing ? .subviews : .all)
            .accessibilityElement(children: .contain).accessibilityLabel(name)
            .accessibilityAction(named: Text(L(collapsed ? "Expand Session" : "Collapse Session")), collapse)
            .accessibilityAction(named: Text("New Tab"), newTab)
            .accessibilityAction(named: Text("Rename session"), beginEditing)
    }
}

/// Where the sidebar's host rows put their glyph and name, so that a connected host's header and an
/// unconnected host's row line up.
enum SidebarHostGeometry {
    static let glyphWidth: CGFloat = 13
    static let glyphSpacing: CGFloat = 5
    static func leading(compact: Bool) -> CGFloat { compact ? 10 : 12 }
    /// How far an unconnected host's card stands in from the sidebar's edges.
    static func cardInset(compact: Bool) -> CGFloat { compact ? 8 : 10 }
}

/// `HostHeaderView`: section header grouping sessions by machine (`This Mac` or each remote host),
/// with collapse chevron, trailing `+` button to create a session on that host, and right-click host menu.
struct SidebarHostHeaderView: View {
    let hostKey: String
    let hostID: UUID?
    let title: String
    let isLocal: Bool
    let hasSessions: Bool
    let collapsed: Bool
    let compact: Bool
    let theme: TerminalTheme
    let motion: Animation?
    let onToggleCollapse: () -> Void
    let onCreateSession: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: SidebarHostGeometry.glyphSpacing) {
            Image(systemName: isLocal ? "laptopcomputer" : "globe")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isLocal ? theme.secondary : theme.accentSolid.opacity(0.9))
                .frame(width: SidebarHostGeometry.glyphWidth)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.foreground.opacity(0.72))
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(theme.tertiary)
                .rotationEffect(.degrees(collapsed ? 0 : 90))
                .opacity((hovering || collapsed) && hasSessions ? 1 : 0)
                .animation(motion, value: collapsed)
            Spacer(minLength: 4)
            Button(action: onCreateSession) {
                Image(systemName: "rectangle.stack.badge.plus")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(hovering ? theme.chromeInk : theme.chromeIcon)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Only on hover, whether or not the host has sessions (an empty host no longer keeps it lit).
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .help("\(L("New Session on")) \(title)")
            .accessibilityLabel("\(L("New Session on")) \(title)")
            .accessibilityIdentifier("fugue-host-header-new-session-\(hostKey)")
        }
        .padding(.leading, SidebarHostGeometry.leading(compact: compact))
        .padding(.trailing, 8)
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            // Only folds or unfolds; creating a session takes the New Session button, even on an empty host.
            if hasSessions {
                onToggleCollapse()
            }
        }
        .contextMenu {
            Button {
                onCreateSession()
            } label: {
                Label("\(L("New Session on")) \(title)", systemImage: "rectangle.stack.badge.plus")
            }
            if let hostID {
                Button {
                    AddRemoteHostWindowController.shared.presentEdit(hostID: hostID, over: NSApp.keyWindow)
                } label: {
                    Label(L("Edit Host…"), systemImage: "pencil")
                }
                Divider()
                Button {
                    RemoteHostManager.shared.reconnect(hostID: hostID)
                } label: {
                    Label(L("Reconnect"), systemImage: "arrow.clockwise")
                }
                Button {
                    RemoteHostManager.shared.disconnect(hostID: hostID)
                } label: {
                    Label(L("Disconnect Host"), systemImage: "bolt.slash")
                }
                Button(role: .destructive) {
                    RemoteHostManager.shared.remove(hostID: hostID)
                } label: {
                    Label(L("Remove Host"), systemImage: "trash")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-host-header-\(hostKey)")
    }
}

/// Native row at the end of the sidebar for a saved remote host without a connection:
/// disconnected, reconnecting or connecting. Its dot and name stand under the glyphs and names of
/// the connected hosts' headers.
struct DisconnectedHostRowView: View {
    let host: RemoteHostRecord
    let state: RemoteHostConnectionState
    let compact: Bool
    let theme: TerminalTheme
    @State private var hovering = false

    var body: some View {
        HStack(spacing: SidebarHostGeometry.glyphSpacing) {
            Circle()
                .fill(state.isTrying ? Color.orange : theme.tertiary)
                .frame(width: 6, height: 6)
                .frame(width: SidebarHostGeometry.glyphWidth)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.foreground.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(state.statusText)
                    .font(.system(size: 10))
                    .foregroundStyle(state.isTrying ? Color.orange : theme.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button {
                RemoteHostManager.shared.reconnect(hostID: host.id)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovering ? theme.chromeInk : theme.chromeIcon)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(L("Reconnect"))
            .accessibilityLabel(L("Reconnect"))
            .accessibilityIdentifier("fugue-disconnected-host-reconnect-\(host.id.uuidString)")
        }
        .padding(.leading, SidebarHostGeometry.leading(compact: compact) - SidebarHostGeometry.cardInset(compact: compact))
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.foreground.opacity(hovering ? 0.06 : 0.035))
        )
        .padding(.horizontal, SidebarHostGeometry.cardInset(compact: compact))
        .onHover { hovering = $0 }
        .contextMenu {
            Button {
                RemoteHostManager.shared.reconnect(hostID: host.id)
            } label: {
                Label(L("Reconnect"), systemImage: "arrow.clockwise")
            }
            Button {
                AddRemoteHostWindowController.shared.presentEdit(host: host, over: NSApp.keyWindow)
            } label: {
                Label(L("Edit Host…"), systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                RemoteHostManager.shared.remove(hostID: host.id)
            } label: {
                Label(L("Remove Host"), systemImage: "trash")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-disconnected-host-\(host.id.uuidString)")
    }
}

private struct SidebarFooterView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var remoteHosts = RemoteHostManager.shared
    let style: WorkspaceTabStyle
    let revision: UInt64
    @State private var filterIconHovered = false
    private var expanded: Bool {
        !model.showSidebarHostFilterPopover &&
        (model.sidebarFilterExpanded || model.isSidebarFiltering || model.sidebarFilterHoverPreview)
    }
    private var filterActive: Bool { model.isSidebarFiltering || model.isHostFiltering }
    private func footerShortcutTooltip(_ title: String, actionID: String, fallback: String) -> ShortcutTip {
        ShortcutTip(title, actionID: actionID, fallback: fallback, controller: model.shortcutController, above: true)
    }
    var body: some View {
        let theme = TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance, paneStyle: model.paneStyle)
        let inset = TabSidebarGeometry.footerHorizontalInset(model.paneStyle)
        HStack(spacing: 6) {
            Group {
            if expanded {
                HStack(spacing: 4) {
                    Button {
                        if model.chromeControlsAdmitted(style: style, revision: revision) {
                            model.showSidebarHostFilterPopover.toggle()
                        }
                    } label: {
                        Image(systemName: filterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(.system(size: SidebarFooterGlyph.filterSize, weight: SidebarFooterGlyph.filterWeight))
                            .foregroundStyle(filterActive ? Color.accentColor : filterIconHovered ? theme.chromeInk : theme.chromeIcon)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .onHover { filterIconHovered = $0 }
                    .resetHoverOnInterruption($filterIconHovered)
                    .shortcutTip(ShortcutTip("Filter Hosts", above: true))
                    .accessibilityLabel("Filter Hosts")
                    .accessibilityIdentifier("fugue-sidebar-filter-button")
                    .sidebarChromeFrame("filterButton")
                    AppKitQueryField(
                        query: $model.sidebarFilterQuery,
                        dark: model.dark,
                        font: .systemFont(ofSize: 12),
                        placeholder: "Filter",
                        placeholderStyle: .foregroundAlpha(0.7),
                        accessibilityLabel: "Filter tabs",
                        accessibilityIdentifier: "fugue-sidebar-filter",
                        initialFocus: .onRequest { model.consumeSidebarFilterFocusRequest() },
                        active: { model.chromeControlsAdmitted(style: style, revision: model.paneGeometryRevision) && model.tabStyle.isSidebar && model.sidebarVisible && (model.sidebarFilterExpanded || model.isSidebarFiltering || model.sidebarFilterHoverPreview) },
                        register: { model.sidebarFilterField = $0 },
                        onMove: { model.moveSidebarFilterSelection($0) },
                        onSubmit: { model.submitSidebarFilter() },
                        onCancel: { model.cancelSidebarFilter() },
                        onEndEditing: { model.sidebarFilterDidEndEditing() }
                    )
                    .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18)
                    if model.isSidebarFiltering {
                        Button {
                            if model.chromeControlsAdmitted(style: style, revision: revision) { model.clearSidebarFilter() }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.tertiary)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .shortcutTip(ShortcutTip("Clear filter", above: true))
                        .accessibilityLabel("Clear filter")
                        .accessibilityIdentifier("fugue-sidebar-filter-clear")
                        .padding(.trailing, 3)
                    } else {
                        Color.clear.frame(width: 5, height: 1).accessibilityHidden(true)
                    }
                }
                // Keeps the filter glyph exactly where the collapsed button drew it,
                // so hovering (which opens the capsule) does not nudge the icon.
                .padding(.leading, 4)
                // Build 1758: a borderless 30 pt capsule washed with 5 % foreground.
                .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30)
                .background(Capsule().fill(theme.foreground.opacity(0.05)))
                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(model.isSidebarFiltering ? 0.45 : 0), lineWidth: 1))
                .sidebarChromeFrame("filterCapsule")
                // the capsule ends 8 pt before the New Session glyph (2x captures).
                .padding(.trailing, -4)
            } else {
                ChromeButton(
                    filterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle",
                    "Filter Hosts",
                    size: SidebarFooterGlyph.filterSize,
                    weight: SidebarFooterGlyph.filterWeight,
                    hitSize: 30,
                    selected: filterActive,
                    hover: .plain,
                    tip: ShortcutTip("Filter Hosts", above: true)
                ) {
                    if model.chromeControlsAdmitted(style: style, revision: revision) {
                        model.showSidebarHostFilterPopover.toggle()
                    }
                }
                .foregroundStyle(filterActive ? Color.accentColor : theme.chromeIcon)
                .accessibilityIdentifier("fugue-sidebar-filter-button")
                .sidebarChromeFrame("filterButton")
            }
            }
            .onHover { hovering in
                if !model.showSidebarHostFilterPopover {
                    model.setSidebarFilterHoverPreview(hovering)
                }
            }
            .onChange(of: expanded) { _, isExpanded in
                if !isExpanded { filterIconHovered = false }
            }
            .onReceive(HoverInterruptionCenter.shared.reset) {
                if model.sidebarFilterHoverPreview { model.setSidebarFilterHoverPreview(false) }
            }
            .popover(isPresented: $model.showSidebarHostFilterPopover, arrowEdge: .top) {
                SidebarHostFilterPopoverView(model: model, remoteHosts: remoteHosts)
            }
            if !expanded { Spacer(minLength: 0) }
            ChromeButton(
                "rectangle.stack.badge.plus",
                remoteHosts.hosts.isEmpty ? "New Session" : "New Session on Host",
                size: SidebarFooterGlyph.newSessionSize,
                hitSize: 30,
                hover: .plain,
                tip: footerShortcutTooltip("New Session", actionID: "newSession", fallback: "⇧⌘N")
            ) {
                if model.chromeControlsAdmitted(style: style, revision: revision) {
                    if remoteHosts.hosts.isEmpty {
                        _ = model.createSession()
                    } else {
                        model.showSidebarHostFilterPopover = false
                        model.showSidebarNewSessionHostPopover.toggle()
                    }
                }
            }
            .popover(isPresented: $model.showSidebarNewSessionHostPopover, arrowEdge: .top) {
                SidebarNewSessionHostPopoverView(model: model, remoteHosts: remoteHosts)
            }
            .accessibilityIdentifier("fugue-sidebar-new-session")
            .sidebarChromeFrame("newSessionButton")
            // `hidesRemoteHostButtonForQuery`: hide Add Remote Host once a filter query is active.
            if !model.isSidebarFiltering {
                ChromeButton(
                    FugueCustomSymbols.globeBadgePlus,
                    "Add Remote Host",
                    size: SidebarFooterGlyph.remoteHostSize,
                    weight: .regular,
                    hitSize: 30,
                    hover: .plain,
                    tip: ShortcutTip("Add Remote Host", above: true)
                ) {
                    if model.chromeControlsAdmitted(style: style, revision: revision) {
                        model.presentAddRemoteHost()
                    }
                }
                .accessibilityIdentifier("fugue-sidebar-add-remote-host")
                .sidebarChromeFrame("addRemoteHostButton")
            }
        }
        .frame(height: 30)
        .foregroundStyle(theme.chromeIcon)
        // the filter glyph and capsule start 1 pt further in (capsule at 10 pt from the edge).
        .padding(.leading, inset + 1).padding(.trailing, inset)
        .padding(.bottom, TabSidebarGeometry.footerBottomInset)
    }
}

/// `SidebarHostFilterPopover` (200 pt wide, floating above the Filter Hosts button):
/// All Hosts, Online Hosts, divider, then each host with "Show Only <host>" row click
/// and trailing checkbox "Show <host>".
private struct SidebarHostFilterPopoverView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var remoteHosts: RemoteHostManager
    @State private var hoveredID: String?

    private var theme: TerminalTheme {
        TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance, paneStyle: model.paneStyle)
    }

    private var allHostKeys: [String] {
        [WorkspaceModel.SidebarHostFilter.localHostKey] + remoteHosts.hosts.map(\.id.uuidString)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            presetRow(
                id: "all",
                title: L("All Hosts"),
                symbol: "square.stack.3d.up",
                selected: model.sidebarHostFilter == .all
            ) {
                model.sidebarHostFilter = .all
            }
            presetRow(
                id: "online",
                title: L("Online Hosts"),
                symbol: "bolt.horizontal.circle",
                selected: model.sidebarHostFilter == .online
            ) {
                model.sidebarHostFilter = .online
            }

            Divider()
                .opacity(0.6)
                .padding(.vertical, 4)
                .padding(.horizontal, 8)

            hostRow(
                hostKey: WorkspaceModel.SidebarHostFilter.localHostKey,
                title: L("This Mac"),
                symbol: "laptopcomputer",
                online: true
            )

            ForEach(remoteHosts.hosts) { host in
                let online = remoteHosts.state(for: host.id).isConnected
                hostRow(
                    hostKey: host.id.uuidString,
                    title: host.displayName,
                    symbol: "globe",
                    online: online
                )
            }
        }
        .padding(5)
        .frame(width: 200)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-sidebar-host-filter-popover")
    }

    private func presetRow(id: String, title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        let hovered = hoveredID == id
        let fg = hovered ? theme.accentOnSolid : theme.foreground
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(fg)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 14)
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(hovered ? fg : theme.secondary)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(fg)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? theme.accentSolid : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? id : (hoveredID == id ? nil : hoveredID) }
        .accessibilityLabel(title)
    }

    private func hostRow(hostKey: String, title: String, symbol: String, online: Bool) -> some View {
        let rowID = "host-\(hostKey)"
        let hovered = hoveredID == rowID
        let checked = model.isHostCheckedInFilter(hostKey)
        let fg = hovered ? theme.accentOnSolid : theme.foreground
        return HStack(spacing: 0) {
            Button {
                model.selectOnlyHostInFilter(hostKey)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(hovered ? fg : (online ? theme.secondary : theme.tertiary))
                        .frame(width: 14)
                    Text(title)
                        .font(.system(size: 13))
                        .foregroundStyle(online ? fg : fg.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                }
                .padding(.leading, 8)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L(format: "Show Only %@", title))

            Button {
                model.toggleHostInFilter(hostKey, allHostKeys: allHostKeys)
            } label: {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        hovered
                            ? theme.accentOnSolid
                            : (checked ? Color.accentColor : theme.tertiary)
                    )
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show \(title)")
            .accessibilityValue(checked ? "On" : "Off")
        }
        .padding(.trailing, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? theme.accentSolid : .clear))
        .onHover { hoveredID = $0 ? rowID : (hoveredID == rowID ? nil : hoveredID) }
    }
}

/// `SidebarFooterView.hostMenu`: floating host picker popover above the sidebar footer's
/// New Session button whenever one or more remote hosts are saved.
private struct SidebarNewSessionHostPopoverView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var remoteHosts: RemoteHostManager
    @State private var hoveredID: String?

    private var theme: TerminalTheme {
        TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance, paneStyle: model.paneStyle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("New Session on Host"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.tertiary)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 5)

            hostActionRow(
                id: "local",
                title: L("This Mac"),
                subtitle: nil,
                symbol: "laptopcomputer",
                online: true
            ) {
                model.showSidebarNewSessionHostPopover = false
                _ = model.createSession()
            }

            ForEach(remoteHosts.hosts) { host in
                let state = remoteHosts.state(for: host.id)
                let online = state.isConnected
                hostActionRow(
                    id: host.id.uuidString,
                    title: host.displayName,
                    subtitle: online ? nil : L("Offline"),
                    symbol: "globe",
                    online: online
                ) {
                    model.showSidebarNewSessionHostPopover = false
                    RemoteHostManager.shared.createSessionOrReconnect(on: host.id)
                }
            }

            Divider()
                .opacity(0.6)
                .padding(.vertical, 4)
                .padding(.horizontal, 8)

            hostActionRow(
                id: "add-remote-host",
                title: L("Add Remote Host…"),
                subtitle: nil,
                symbol: FugueCustomSymbols.globeBadgePlus,
                online: true
            ) {
                model.showSidebarNewSessionHostPopover = false
                model.presentAddRemoteHost()
            }
        }
        .padding(5)
        .frame(width: 214)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-sidebar-new-session-host-popover")
    }

    private func hostActionRow(
        id: String,
        title: String,
        subtitle: String?,
        symbol: String,
        online: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredID == id
        let fg = hovered ? theme.accentOnSolid : theme.foreground
        return Button(action: action) {
            HStack(spacing: 8) {
                if symbol == FugueCustomSymbols.globeBadgePlus,
                   let nsImg = FugueCustomSymbols.nsImage(named: symbol, pointSize: 12, weight: .regular) {
                    Image(nsImage: nsImg)
                        .renderingMode(.template)
                        .foregroundStyle(hovered ? fg : theme.secondary)
                        .frame(width: 15)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(hovered ? fg : (online ? theme.secondary : theme.tertiary))
                        .frame(width: 15)
                }
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(online ? fg : fg.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(hovered ? fg.opacity(0.85) : theme.tertiary)
                } else if id != "add-remote-host" && id != "local" {
                    Circle()
                        .fill(hovered ? fg : Color.green)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? theme.accentSolid : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hoveredID = $0 ? id : (hoveredID == id ? nil : hoveredID) }
        .accessibilityLabel(title)
        .accessibilityIdentifier("fugue-new-session-host-row-\(id)")
    }
}

/// Build 1758 footer glyphs, matched by rendered size and ink coverage: the filter
/// is 15 pt regular, New Session 13 pt medium, and Add Remote Host 14 pt regular.
enum SidebarGroupHeaderGlyph {
    static let newTabSize: CGFloat = 13
    static let newTabWeight: Font.Weight = .regular
    static let chevronSize: CGFloat = 11
    static let chevronWeight: Font.Weight = .semibold
}

enum SidebarFooterGlyph {
    static let filterSize: CGFloat = 15
    static let filterWeight: Font.Weight = .regular
    static let newSessionSize: CGFloat = 13
    static let remoteHostSize: CGFloat = 14
}

private struct SidebarChromeGeometryKey: PreferenceKey {
    static var defaultValue: [String: NSRect] { [:] }
    static func reduce(value: inout [String: NSRect], nextValue: () -> [String: NSRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private extension View {
    func transientOverlayFrame(_ key: String, model: WorkspaceModel) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: TransientOverlayFrameKey.self, value: [key: geometry.frame(in: .global)])
            }
        }
        .onPreferenceChange(TransientOverlayFrameKey.self) { frames in
            for (name, frame) in frames { model.transientOverlayFrames[name] = frame }
        }
    }
    func sidebarChromeFrame(_ key: String) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: SidebarChromeGeometryKey.self,
                                       value: [key: geometry.frame(in: .named("fugue-workspace-root"))])
            }
        }
    }
}

struct WorkspaceIdentityLabel: View {
    let name: String
    var paneStyle: WorkspacePaneStyle = .comfortable
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "rectangle.stack").font(.system(size: 13)).frame(width: paneStyle == .compact ? 14 : 16)
            Text(name).font(.system(size: 12, weight: .medium))
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 110, alignment: .leading)
        }.frame(height: 28)
    }
}

private struct FadingTabCaption: View {
    let text: Text
    /// nil fills the room the row leaves (sidebar rows).
    let width: CGFloat?
    var body: some View {
        // Clip an overlong caption at the end and fade its last points; no ellipsis.
        Group {
            if let width {
                text.fixedSize(horizontal: true, vertical: true).frame(width: width, alignment: .leading)
            } else {
                text.lineLimit(1).hidden().frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .leading) { text.fixedSize(horizontal: true, vertical: true) }
            }
        }
            .clipped()
            .mask(alignment: .trailing) {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: min(6, width ?? 6))
                }
            }
    }
}

struct TabTearoffCard: View {
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @Environment(\.workspaceWindowActive) private var windowActive
    @ObservedObject var pane: TerminalPane
    let label: String?
    let count: Int
    let iconPanes: [TerminalPane]
    var iconPreferences = TabIconPreferences.standard
    let dark: Bool
    let paneStyle: WorkspacePaneStyle
    let sidebar: Bool
    @ObservedObject var render: TabLiftRenderState
    var body: some View {
        let theme = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
        let iconCount = min(iconPanes.count, count, iconPreferences.maximumIcons)
        let f = CGFloat(min(1, max(0, render.expansion)))
        let compact = sidebar || paneStyle == .compact
        let prominent = paneStyle == .comfortable
        let slot = ProgramIconStackGeometry.slotWidth(count: iconCount, prominent: prominent)
        let initialSlot = compact ? ProgramIconStackGeometry.slotWidth(count: iconCount, prominent: false) : slot
        let glyphSlot = initialSlot + (slot - initialSlot) * f
        let header = render.capsuleHeight + (render.cardHeaderHeight - render.capsuleHeight) * f
        let initialGlyphHeight: CGFloat = compact ? 20 : 24
        let glyphHeight = initialGlyphHeight + ((prominent ? 24 : 20) - initialGlyphHeight) * f
        let radius = render.capsuleHeight / 2 + (10 - render.capsuleHeight / 2) * f
        let inset = sidebar ? 0 : 1 - f
        let words = pane.tabCaption(label: label, showsPath: true)
        let caption = Text(words.title) + Text(words.detail.isEmpty ? "" : " " + words.detail)
            .foregroundColor(theme.foreground.opacity(0.6 * ((sidebar ? label == nil : count == 1) ? 1 : f)))
        VStack(spacing: 0) {
            Group {
            if sidebar {
            HStack(spacing: iconCount == 0 ? 0 : compact ? 7 + f : 8) {
                ProgramIconStack(panes: iconPanes, count: iconCount, dark: dark, prominent: prominent, preferences: iconPreferences)
                    .scaleEffect(slot > 0 ? glyphSlot / slot : 1).frame(width: glyphSlot, height: glyphHeight)
                caption.font(.system(size: 12, weight: sidebar && f == 0 ? .medium : .regular))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                StatusDot(pane: pane, color: theme.foreground, paused: !windowActive).opacity(1 - f)
                Color.clear.frame(width: 9.5 * (1 - f), height: 9.5)
            }.padding(.horizontal, compact ? 10 + 2 * f : 12).frame(height: header)
            } else {
                let padding: CGFloat = compact ? 10 + 2 * f : 12
                let spacing: CGFloat = iconCount == 0 ? 0 : compact ? 7 + f : ProgramIconStackGeometry.captionSpacing(count: iconCount, prominent: true) * (1 - f) + 8 * f
                let reserved = pane.isWorking ? (WorkingDots.width + spacing) * (1 - f) : 0
                HStack(spacing: spacing) {
                    ProgramIconStack(panes: iconPanes, count: iconCount, dark: dark, prominent: prominent, preferences: iconPreferences)
                        .scaleEffect(slot > 0 ? glyphSlot / slot : 1).frame(width: glyphSlot, height: glyphHeight)
                    FadingTabCaption(text: caption.font(.system(size: 12)),
                        width: max(0, render.size.width - padding * 2 - glyphSlot - spacing - reserved))
                }.padding(.horizontal, padding)
                    .frame(width: render.size.width, height: header, alignment: .leading).clipped()
                    .overlay(alignment: .trailing) {
                        StatusDot(pane: pane, color: theme.foreground, paused: !windowActive).opacity(1 - f).padding(.trailing, padding)
                    }
            }
            }
            Group {
                if let image = render.image { Image(nsImage: image).resizable().interpolation(.high) }
                else { Color.clear }
            }.frame(width: max(0, render.size.width - 12 * f), height: max(0, render.size.height - header - 12 * f))
                .clipShape(RoundedRectangle(cornerRadius: 4 * f)).padding(6 * f)
        }.frame(width: render.size.width, height: render.size.height)
            .foregroundStyle(theme.foreground)
            .background {
                if interfaceAppearance.isGlass || !interfaceAppearance.tintWithTheme || !windowActive { WorkspaceMaterialSurface(appearance: interfaceAppearance, role: .tab, dark: dark, tint: theme.colors.background, radius: radius, paneStyle: paneStyle).allowsHitTesting(false).accessibilityHidden(true) }
                else { RoundedRectangle(cornerRadius: radius).inset(by: inset).fill(theme.selectedTabSurface) }
            }
            .overlay {
                if !interfaceAppearance.isGlass && interfaceAppearance.tintWithTheme && windowActive {
                RoundedRectangle(cornerRadius: radius).strokeBorder(theme.horizontalTabStrokeOuter, lineWidth: 0.5).padding(inset)
                    .opacity(sidebar ? f : 1)
                RoundedRectangle(cornerRadius: radius).strokeBorder(theme.horizontalTabStrokeInner, lineWidth: 0.5).padding(inset + 0.5)
                    .opacity(sidebar ? f : 1)
                if sidebar { RoundedRectangle(cornerRadius: radius).strokeBorder(theme.border, lineWidth: 1).opacity(1 - f) }
                }
            }
            .transaction { $0.animation = nil; $0.disablesAnimations = true }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Where a working Activity row draws its dots, so Close can take their place on hover.
private struct TabCloseSlotKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// When a tab row keeps asking for a tab whose program waits for the user or failed, as Build 2275
/// does (`TabAttention`).
enum TabAttentionRule {
    /// Not for a muted tab, with "Bounce tab icons" off, on an Activity row (it sits under its
    /// state's header), or for the tab the user is looking at.
    static func asks(bounces: Bool, muted: Bool, activityRow: Bool, selected: Bool, windowActive: Bool) -> Bool {
        bounces && !muted && !activityRow && !(selected && windowActive)
    }

    /// What a waiting tab's caption shows by turns with its title: the program's question or
    /// request, or "Waiting for you" when it reported none.
    static func waitingMessage(asks: Bool, status: ProgramStatus?) -> String? {
        guard asks, let status, status.state == 3 else { return nil }
        return TabAttention.caption(status.message) ?? L("Waiting for you")
    }

    /// The icon hops while the tab waits, and while a failure on it is unseen.
    static func hops(asks: Bool, status: ProgramStatus?, unseen: ProgramStatus?) -> Bool {
        asks && (status?.state == 3 || unseen?.state == 4)
    }
}

private struct TabPill: View {
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @Environment(\.workspaceWindowActive) private var windowActive
    @ObservedObject var pane: TerminalPane
    /// The pane whose state the row shows: the tab's rollup best block with server activity (D2),
    /// else the focused pane (`pane`, whose title the row shows).
    @ObservedObject var statusPane: TerminalPane
    var label: String?, count: Int, selected: Bool, dark: Bool
    /// A block of the tab with an unseen report, when it is not `statusPane` (server activity).
    var unseenPane: TerminalPane? = nil
    var iconPanes: [TerminalPane]
    var iconAnimation: Animation?
    var iconPreferences = TabIconPreferences.standard
    var paneStyle: WorkspacePaneStyle = .comfortable
    var sidebar = false
    var sidebarWidth = TabSidebarGeometry.width
    var sidebarTextSize: CGFloat = 13
    var horizontalWidth = PaneGeometry.tabWidth
    var tabID: UUID?
    var muted = false
    var shortcutHint: Int? = nil
    var activityDetail: TabActivityDetail? = nil
    var bouncesTabIcons = false
    var suppressHover = false
    /// The strip's own pointer tracking has the pointer on this row. AppKit can end SwiftUI's
    /// hover although the pointer stayed put (around the click that selects the row); Close
    /// still shows then.
    var pointerOnRow = false
    /// The selected row's height while it glides between the session and Activity lists.
    var rowHeightOverride: CGFloat? = nil
    var sidebarBranch: SidebarActiveBranch? = nil
    var showsDivider = false
    var select: () -> Void, close: () -> Void
    @State private var hovering = false
    @State private var iconBounceOffset: CGFloat = 0
    private var rowHovered: Bool { (hovering || pointerOnRow) && !suppressHover && windowActive }
    /// The front tile's unseen-report dot; the selected tab is on screen, so it never has one.
    @ViewBuilder private var unseenDot: some View {
        if !selected && iconCount(sidebar: sidebar) > 0 {
            let side: CGFloat = !sidebar && paneStyle == .comfortable ? 22 : 18
            UnseenStatusDot(pane: unseenPane ?? statusPane, side: side, dark: dark)
        }
    }
    private func iconCount(sidebar: Bool) -> Int { min(iconPanes.count, count, iconPreferences.maximumIcons) }
    /// A working Activity row draws its dots on the title line, and the UI puts Close there too.
    private var closesInDotsSlot: Bool { activityDetail?.state == .working }
    private var asksForAttention: Bool {
        TabAttentionRule.asks(bounces: bouncesTabIcons, muted: muted, activityRow: activityDetail != nil,
                              selected: selected, windowActive: windowActive)
    }
    private var waitingMessage: String? {
        TabAttentionRule.waitingMessage(asks: asksForAttention, status: statusPane.tabAttention)
    }
    private var hops: Bool {
        TabAttentionRule.hops(asks: asksForAttention, status: statusPane.tabAttention,
                              unseen: (unseenPane ?? statusPane).unseenStatus)
    }
    private func closeButton(_ theme: TerminalTheme) -> some View {
        let hovered = rowHovered
        return TabCloseButton(theme: theme, tipEnabled: hovered, action: close)
            .background { if let tabID, rowHeightOverride == nil { GeometryReader { geometry in
                Color.clear.preference(key: TabStripContentGeometryKey.self,
                    value: TabStripContentGeometry(
                        branchTag: sidebarBranch?.rawValue ?? 0,
                        closeFrames: [tabID: geometry.frame(in: .named("workspace-tab-document"))]
                    ))
            } } }
            .opacity(hovered ? 1 : 0).allowsHitTesting(hovered).accessibilityHidden(false)
    }
    var body: some View {
        let theme = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
        let iconCount = min(iconPanes.count, count, iconPreferences.maximumIcons)
        let prominent = !sidebar && paneStyle == .comfortable
        let hovered = rowHovered
        // Build 1853: sidebar titles and paths share the Sidebar text size, regular even when selected.
        let words = pane.tabCaption(label: label, showsPath: sidebar ? label == nil : !selected || count == 1)
        let caption = Text(words.title).font(.system(size: sidebar ? sidebarTextSize : 12, weight: .regular)) +
            Text(words.detail.isEmpty ? "" : " " + words.detail).font(.system(size: sidebar ? sidebarTextSize : 12)).foregroundColor(theme.foreground.opacity(0.6))
        ZStack(alignment: .trailing) {
            Button(action: select) {
                Group {
                if sidebar {
                HStack(spacing: ProgramIconStackGeometry.captionSpacing(count: iconCount, prominent: prominent)) {
                    ProgramIconStack(panes: iconPanes, count: iconCount, dark: dark, prominent: prominent, animation: iconAnimation, preferences: iconPreferences, selectedTab: selected)
                        .overlay(alignment: .topLeading) { unseenDot }
                        .offset(y: iconBounceOffset)
                        .tabAttentionHop(active: hops)
                    if let activityDetail {
                        // Build 1758 priority view: title over the session name and the state's age.
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                let words = pane.activityCaption(label: label)
                                (Text(words.title).font(.system(size: 12, weight: selected ? .medium : .regular))
                                    + Text(words.detail.isEmpty ? "" : " " + words.detail).font(.system(size: 12)).foregroundColor(theme.foreground.opacity(0.6)))
                                    .lineLimit(1).truncationMode(.middle)
                                if activityDetail.state == .working {
                                    Spacer(minLength: 0)
                                    // Baseline: hovered, Close takes the dots' place; the age line stays.
                                    // Background work alone (subagents, shells after the turn) shows the
                                    // same dots; only VoiceOver hears what they stand for.
                                    let backgroundLabel = StatusDot.backgroundLabel(statusPane.backgroundPhase)
                                    WorkingDots(color: theme.foreground, paused: !windowActive || hovered)
                                        .accessibilityElement()
                                        .accessibilityLabel(backgroundLabel ?? "")
                                        .accessibilityHidden(backgroundLabel == nil)
                                        .opacity(hovered ? 0 : 1)
                                        .anchorPreference(key: TabCloseSlotKey.self, value: .bounds) { $0 }
                                }
                            }
                            HStack(spacing: 6) {
                                Text(activityDetail.line).font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(theme.foreground.opacity(0.5)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                // The agent's to-do progress ("3/7") while its list has items left.
                                if let todoProgress = statusPane.serverActivity?.todos?.rowProgressText {
                                    ActivityTodoProgress(text: todoProgress, color: theme.foreground)
                                }
                                Text(activityDetail.age).font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(theme.foreground.opacity(0.42)).lineLimit(1)
                            }
                        }.padding(.trailing, 2.5).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        // Build 1758: an unselected row's caption sits at 70 %, its path at 60 % of that.
                        TabAttentionCaption(message: waitingMessage, font: .systemFont(ofSize: sidebarTextSize), color: theme.foreground) {
                            FadingTabCaption(text: caption, width: nil)
                        }.opacity(selected ? 1 : 0.7)
                    }
                    if activityDetail != nil {
                        // The group header names the state; the row carries no status glyph.
                    } else {
                    if muted {
                        Image(systemName: "speaker.slash")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(theme.tertiary)
                            .frame(width: 11, height: 11)
                            .accessibilityHidden(true)
                    } else if statusPane.isWorking {
                        // The dots are drawn in Close's slot (below); this keeps the caption's room.
                        Color.clear.frame(width: WorkingDots.width, height: 10).accessibilityHidden(true)
                    }
                    // Reserve the same space in both hover states.
                    Color.clear.frame(width: 9.5, height: 9.5).accessibilityHidden(true)
                    }
                // Build 1853 sidebar rows: the icon and 13 pt title start 1 pt further in than 1758's
                // (2x captures: title ink at 39 pt from the row edge); the trailing side is unchanged.
                }.padding(.leading, prominent ? 12 : 11).padding(.trailing, prominent ? 12 : 10)
                } else {
                    let inset: CGFloat = prominent ? 12 : 10
                    let iconSlot = ProgramIconStackGeometry.slotWidth(count: iconCount, prominent: prominent)
                    let spacing = ProgramIconStackGeometry.captionSpacing(count: iconCount, prominent: prominent)
                    let working = !muted && statusPane.isWorking
                    let trailingSlot: CGFloat = muted ? (11 + spacing) : (working ? WorkingDots.width + spacing : 0)
                    let captionWidth = max(0, horizontalWidth - inset * 2 - iconSlot - spacing - trailingSlot)
                    HStack(spacing: spacing) {
                        ProgramIconStack(panes: iconPanes, count: iconCount, dark: dark, prominent: prominent, animation: iconAnimation, preferences: iconPreferences, selectedTab: selected)
                            .overlay(alignment: .topLeading) { unseenDot }
                            .offset(y: iconBounceOffset)
                            .tabAttentionHop(active: hops)
                        TabAttentionCaption(message: waitingMessage, font: .systemFont(ofSize: 12), color: theme.foreground) {
                            FadingTabCaption(text: caption, width: captionWidth)
                        }.opacity(selected ? 1 : 0.7)
                        if muted {
                            Image(systemName: "speaker.slash")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(theme.tertiary)
                                .frame(width: 11)
                                .accessibilityHidden(true)
                        } else if working {
                            // Drawn in Close's slot (below); this keeps the caption's room.
                            Color.clear.frame(width: WorkingDots.width, height: 10).accessibilityHidden(true)
                        }
                    }.padding(.horizontal, inset)
                }
                }
                    .frame(width: sidebar ? sidebarWidth - TabSidebarGeometry.rowInset * 2 : horizontalWidth,
                           height: rowHeightOverride ?? (sidebar ? (activityDetail == nil ? TabSidebarGeometry.rowHeight : TabActivityDetail.rowHeight) : paneStyle.geometry.tabHeight), alignment: .leading)
                    .clipped()
                    .animation(iconAnimation, value: iconPanes.map(\.id))
                    .contentShape(Capsule())
                    .background {
                        if sidebar && hovered && !selected {
                            // Build 1758: a hovered sidebar row gets a faint foreground wash.
                            Capsule().fill(theme.foreground.opacity(0.04)).allowsHitTesting(false).accessibilityHidden(true)
                        }
                        if selected {
                            Group {
                                if interfaceAppearance.isGlass || !interfaceAppearance.tintWithTheme || !windowActive { WorkspaceMaterialSurface(appearance: interfaceAppearance, role: .tab, dark: dark, tint: theme.colors.background, radius: 30, paneStyle: paneStyle).clipShape(Capsule()).allowsHitTesting(false).accessibilityHidden(true) }
                                else { Capsule().fill(theme.selectedTabSurface) }
                            }.shadow(color: .black.opacity(interfaceAppearance.isGlass || !interfaceAppearance.tintWithTheme || !windowActive ? 0 : sidebar ? 0.04 : dark ? 0 : 0.12), radius: sidebar ? 2 : 1.5, x: 0, y: sidebar ? 1 : 0.5)
                                .padding(sidebar ? 0 : HorizontalTabGeometry.selectionInset)
                        }
                    }
                    .overlay {
                        if selected && !interfaceAppearance.isGlass && interfaceAppearance.tintWithTheme && windowActive {
                            if sidebar { Capsule().strokeBorder(theme.border, lineWidth: 1) }
                            else {
                                Capsule().strokeBorder(theme.horizontalTabStrokeOuter, lineWidth: HorizontalTabGeometry.strokeBand)
                                    .padding(HorizontalTabGeometry.selectionInset)
                                Capsule().strokeBorder(theme.horizontalTabStrokeInner, lineWidth: HorizontalTabGeometry.strokeBand)
                                    .padding(HorizontalTabGeometry.selectionInset + HorizontalTabGeometry.strokeBand)
                            }
                        }
                    }
            }.buttonStyle(.plain)
                .accessibilityLabel("Tab \(pane.agentCommand == nil ? label ?? pane.title : words.title + " " + words.detail)")
                .accessibilityValue(muted ? "Muted" : statusPane.tabAttentionSummary)
                .accessibilityAddTraits(selected ? .isSelected : [])
            if let shortcutHint, !hovered {
                Text("⌘\(shortcutHint)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.secondary)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(theme.chrome.opacity(0.94)))
                    .overlay(Capsule().strokeBorder(theme.border.opacity(0.85), lineWidth: 0.5))
                    .padding(.trailing, 6)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("fugue-tab-shortcut-hint-\(shortcutHint)")
            }
            // Build 1853 draws a working tab's dots where Close appears on hover, centred on the same
            // point; the hovered row shows only Close.
            if !muted, statusPane.isWorking, activityDetail == nil {
                StatusDot(pane: statusPane, color: theme.foreground, paused: !windowActive || hovered)
                    .frame(width: 22, height: 22)
                    .opacity(hovered ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .padding(.trailing, TabCloseButton.trailingInset)
            }
            // A sibling button keeps Close independently accessible and prevents
            // the selection button from swallowing its native action.
            if !closesInDotsSlot { closeButton(theme).padding(.trailing, TabCloseButton.trailingInset) }
        }.overlayPreferenceValue(TabCloseSlotKey.self) { slot in
            if closesInDotsSlot, let slot {
                GeometryReader { proxy in
                    let rect = proxy[slot]
                    closeButton(theme).position(x: rect.midX, y: rect.midY)
                }
            }
        }.overlay(alignment: .trailing) {
            if showsDivider { Rectangle().fill(theme.horizontalTabDivider)
                .frame(width: HorizontalTabGeometry.dividerWidth, height: HorizontalTabGeometry.dividerHeight).allowsHitTesting(false).accessibilityHidden(true) }
        }.onHover { hovering = $0 }
            .resetHoverOnInterruption($hovering)
            .onChange(of: suppressHover) { _, suppressed in if suppressed { hovering = false } }
            .onChange(of: windowActive) { _, active in if !active { hovering = false } }
            .onChange(of: statusPane.tabAttention?.state) { oldState, newState in
                guard bouncesTabIcons, let newState, newState >= 2, newState != oldState else { return }
                withAnimation(.interpolatingSpring(stiffness: 380, damping: 14)) {
                    iconBounceOffset = -3.5
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                    withAnimation(.interpolatingSpring(stiffness: 340, damping: 18)) {
                        iconBounceOffset = 0
                    }
                }
            }
            .accessibilityElement(children: .contain)
            // Build 1758 shows the tab card on hover, not a system tooltip; the card names the status.

    }
}

private struct PaneCard: View {
    @ObservedObject var pane: TerminalPane
    let workspace: WorkspaceModel
    @ObservedObject var paneDragging: PaneDragController
    let corners: RectangleCornerRadii
    let chrome: PaneHeaderChromeInsets
    /// The card's settled size in this layout; an animation interpolates the frame toward it.
    let layoutSize: NSSize
    var focused: Bool, fontSize: CGFloat, dark: Bool, zoomed: Bool, canZoom: Bool, canClose: Bool
    var canSplitColumns: Bool, canSplitRows: Bool
    var floating: Bool, canFloat: Bool
    var floatingGroupID: UUID?
    var moveFloating: ((NSSize) -> NSSize)?
    var presentation: PanePresentation
    var focus: () -> Void, split: (SplitAxis) -> Void, float: () -> Void, zoom: () -> Void, close: () -> Void, reset: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func paneShortcutTooltip(_ title: String, actionID: String, fallback: String) -> ShortcutTip {
        ShortcutTip(title, actionID: actionID, fallback: fallback, controller: workspace.shortcutController)
    }

    /// Build 1853 pane header menu: Rename Pane…, Reset; Split Right/Down; Float/Zoom; Close,
    /// with every icon in the theme accent.
    func headerMenu(accent: NSColor) -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: L(title), symbol: symbol, enabled: enabled, handler: action)
            if let image = item.image?.withSymbolConfiguration(.init(paletteColors: [accent])) { image.isTemplate = false; item.image = image }
            menu.addItem(item)
        }
        add("Rename Pane…", "pencil") { [paneID = pane.id, workspace] in focus(); workspace.renamePane(paneID) }
        add("Relay to Agent…", "arrow.triangle.branch") { [paneID = pane.id, workspace] in focus(); workspace.openAgentRelayPalette(for: paneID) }
        if let partnerInfo = workspace.relayPartnerPane(for: pane.id) {
            add(L(format: "Return Findings to %@", partnerInfo.partner.displayTitle), "arrow.uturn.backward.circle") { [paneID = pane.id, workspace] in
                Task { @MainActor in
                    _ = await workspace.returnRelayFindingsToPartnerAsync(from: paneID)
                }
            }
            add(L(format: "Focus Relay Partner (%@)", partnerInfo.partner.displayTitle), "scope") { [partnerID = partnerInfo.partner.id, workspace] in
                workspace.selectNotificationPane(partnerID)
            }
        }
        if let feishu = workspace.feishuBridge, feishu.preferences.enabled && feishu.preferences.isConfigured {
            let isBoundToFeishu = feishu.boundTopics[pane.id] != nil
            let isAgentPane = FeishuBridgeCoordinator.isAgentCandidatePane(pane)
            if isAgentPane {
                add(isBoundToFeishu ? "Sync Card to Feishu" : "Bind & Stream to Feishu", "paperplane") { [pane, workspace] in
                    workspace.feishuBridge?.syncSpecificPane(pane, in: workspace)
                }
            }
            if isBoundToFeishu {
                add("Unbind from Feishu", "link.badge.plus") { [paneID = pane.id, workspace] in
                    workspace.feishuBridge?.unbindPane(paneID)
                }
            }
        }
        add("Reset Terminal", "arrow.counterclockwise", reset)
        menu.addItem(.separator())
        add("Split Right", "rectangle.split.2x1", enabled: !zoomed && canSplitColumns) { split(.columns) }
        add("Split Down", "rectangle.split.1x2", enabled: !zoomed && canSplitRows) { split(.rows) }
        menu.addItem(.separator())
        add(floating ? "Dock Pane" : "Float Pane", "rectangle.on.rectangle", enabled: canFloat, float)
        add(zoomed ? "Restore Pane" : "Zoom Pane", zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", enabled: canZoom, zoom)
        menu.addItem(.separator())
        add("Close Pane", "xmark", enabled: canClose, close)
        return menu
    }

    var body: some View {
        let usesNativeSurface = workspace.interfaceAppearance.isGlass || (!workspace.windowActive && workspace.fadeInactiveWindows && presentation.faded)
        let geometry = PaneStyleGeometry(style: workspace.paneStyle, showsPaneHeaders: workspace.showsPaneHeaders, floating: floating, tabStyle: workspace.tabStyle)
        let showsHeader = geometry.headerHeight > 0
        let theme = TerminalTheme(dark: dark, theme: workspace.theme, interface: workspace.interfaceAppearance, paneStyle: workspace.paneStyle, floating: floating)
        let programBackground = workspace.chromeProgramBackground(for: pane)
        let usesDefaultMaterialSurface = usesNativeSurface && programBackground == nil
        let headerTheme = programBackground.map { TerminalTheme(dark: TerminalTheme.headerDark(background: $0)) } ?? theme
        let headerSurface = programBackground ?? (presentation.faded ? theme.inactiveHeaderSurfaceRGB : theme.colors.background)
        let headerUnderlay = programBackground ?? (presentation.contentOpacity < 1 ? theme.contentTintRGB : headerSurface)
        let headerSource = PaneFadePaint.sourceSurface(headerSurface, over: headerUnderlay, opacity: presentation.contentOpacity)
        VStack(spacing: 0) {
            PaneHeader(paneID: pane.id, paneStyle: workspace.paneStyle, title: pane.headerCaption.title, path: pane.headerCaption.detail, exited: pane.exited,
                symbol: paneDragging.payload?.pane == pane.id ? "arrow.up.and.down.and.arrow.left.and.right" : processSymbol(pane.title),
                foreground: NSColor(rgb: headerTheme.colors.foreground), secondary: NSColor(rgb: headerTheme.colors.secondary),
                actionInk: headerTheme.chromeInkColor,
                opacity: presentation.contentOpacity, showsActions: showsHeader && presentation.showsActions,
                revealsActionsOnHover: showsHeader,
                status: pane.attention, commands: headerCommands,
                eligible: { [revision = workspace.paneGeometryRevision] in
                    workspace.headerHeight(for: pane.id) > 0 && workspace.paneGeometryRevision == revision &&
                    workspace.presentsPane(pane) && pane.view?.window === workspace.window
                }, focus: focus, doubleClick: { if let window = workspace.window { TitlebarDoubleClick.perform(window) } },
                commandsAdmitted: {
                    !workspace.settingsBlocksInput && !workspace.showPalette &&
                    !workspace.showActivity && workspace.pathBrowser == nil && workspace.error == nil &&
                    workspace.window?.attachedSheet == nil && NSApp.modalWindow == nil
                }, background: usesDefaultMaterialSurface ? nil : NSColor(rgb: headerSource), presentationRevision: workspace.paneGeometryRevision,
                visible: showsHeader, floating: floating, tabStyle: workspace.tabStyle, chrome: chrome,
                chromeSpring: workspace.animationStyle.spring(chrome: true, reduceMotion: reduceMotion),
                program: paneDragging.payload?.pane == pane.id ? nil : pane.tileProgramName,
                tipPalette: ShortcutTipPalette(theme: TerminalTheme(dark: workspace.dark, theme: workspace.theme, interface: workspace.interfaceAppearance)),
                accent: NSColor(rgb: headerTheme.colors.accentSolid))
                .frame(height: geometry.headerHeight).contentShape(Rectangle())
                .background(usesDefaultMaterialSurface ? Color.clear : Color(hex: headerUnderlay))
                .overlay(alignment: .leading) {
                    if let moveFloating, !zoomed {
                        FloatingPointerHandle(paneID: pane.id, groupID: floatingGroupID, focus: focus,
                            doubleClick: { if workspace.canZoom(pane.id) { zoom() } },
                            presentationEligible: { [revision = workspace.paneGeometryRevision] in workspace.headerHeight(for: pane.id) > 0 && workspace.paneGeometryRevision == revision && workspace.presentsPane(pane) && workspace.zoomed == nil && pane.view?.window === workspace.window },
                            paneStyle: workspace.paneStyle, geometryRevision: workspace.paneGeometryRevision,
                            drag: moveFloating)
                            .padding(.leading, geometry.headerDragLeading + chrome.leading).padding(.trailing, PaneGeometry.headerDragTrailing + chrome.trailing)
                    } else if !floating, !zoomed {
                        PaneMoveHandle(model: workspace, paneID: pane.id)
                            .padding(.leading, geometry.headerDragLeading + chrome.leading).padding(.trailing, PaneGeometry.headerDragTrailing + chrome.trailing)
                    }
                }
                .overlay { RightClickMenuCatcher { headerMenu(accent: NSColor(theme.accentSolid)) }.accessibilityHidden(true) }
                .allowsHitTesting(showsHeader)
                .accessibilityHidden(!showsHeader)
            TerminalSurface(pane: pane, fontSize: fontSize, typography: workspace.typography, dark: dark, fadedSurface: presentation.faded, paneStyle: workspace.paneStyle,
                            contentOpacity: presentation.contentOpacity, improveTextContrast: workspace.effectiveTextContrast, selectionPreferences:workspace.selectionPreferences, cursorPreferences: workspace.terminalBehavior.cursor, inputPreferences: workspace.terminalInput, paddingPreferences: workspace.terminalPadding, colorPreferences: workspace.terminalColors, floating: floating, delegatesDefaultBackground: usesDefaultMaterialSurface, headerAbove: showsHeader,
                            metalRendererEnabled: workspace.developer.enabled && workspace.developer.metalTerminalRenderer,
                            smoothTerminalResizing: workspace.smoothTerminalResizing,
                            gridHold: workspace.terminalGridHold,
                            layoutTarget: NSSize(width: layoutSize.width, height: max(0, layoutSize.height - geometry.headerHeight)))
                .overlay(alignment: .topTrailing) {
                    GeometryReader { geometry in
                        let findWidth = max(0, min(360, geometry.size.width - TerminalFindGeometry.outerInset * 2))
                        // Mount once: Cmd+F can focus the native field in the opening event.
                        VStack(alignment: .trailing, spacing: 6) {
                            TerminalFindBar(pane: pane, dark: dark)
                                .frame(width: findWidth, height: TerminalFindGeometry.height)
                            if pane.searchOpen && !pane.searchQuery.isEmpty && !pane.historyMatches.isEmpty {
                                TerminalHistorySearchPanel(pane: pane, dark: dark)
                                    .frame(width: findWidth)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(TerminalFindGeometry.outerInset)
                    }.allowsHitTesting(pane.searchOpen)
                }
                .overlay {
                    // A tint changes pixels, never terminal selection, input or hit testing.
                    if presentation.contentOpacity < 1 && !usesDefaultMaterialSurface {
                        theme.contentTint.opacity(presentation.contentTintOpacity).allowsHitTesting(false)
                    }
                }
        }
        .clipShape(UnevenRoundedRectangle(cornerRadii: corners, style: .continuous))
         .background {
            if usesDefaultMaterialSurface {
                if floating && workspace.interfaceAppearance.isGlass {
                    Color.clear
                } else {
                    WorkspaceMaterialSurface(appearance:workspace.interfaceAppearance,role:.pane,dark:dark,
                        tint:workspace.theme?.resolvedRoles.background ?? theme.colors.background,radius:max(corners.topLeading,corners.topTrailing,corners.bottomLeading,corners.bottomTrailing),focused:focused,paneStyle:workspace.paneStyle)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            } else { UnevenRoundedRectangle(cornerRadii: corners, style: .continuous).fill(programBackground.map { Color(hex: $0) } ?? (presentation.faded ? theme.inactiveSurface : theme.background)) }
        }
        .overlay(UnevenRoundedRectangle(cornerRadii: corners, style: .continuous)
            .strokeBorder(usesNativeSurface ? .clear:theme.border, lineWidth: geometry.borderWidth))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pane.displayTitle) pane")
    }
    private var headerCommands: [PaneHeaderCommand] {
        var commands: [PaneHeaderCommand] = []
        if !zoomed {
            if workspace.isPaneButtonVisible(.splitRight) {
                commands.append(PaneHeaderCommand(id: .splitRight, symbol: "rectangle.split.2x1", label: canSplitColumns ? "Split Right" : "Widen window to split right",
                    toolTip: canSplitColumns ? paneShortcutTooltip("Split Right", actionID: "splitColumns", fallback: "⌘D") : ShortcutTip("Widen window to split right"),
                    enabled: canSplitColumns, action: { split(.columns) },
                    admitted: { workspace.zoomed == nil && workspace.canSplit(.columns, pane: pane.id) }))
            }
            if workspace.isPaneButtonVisible(.splitDown) {
                commands.append(PaneHeaderCommand(id: .splitDown, symbol: "rectangle.split.1x2", label: canSplitRows ? "Split Down" : "Enlarge window to split down",
                    toolTip: canSplitRows ? paneShortcutTooltip("Split Down", actionID: "splitRows", fallback: "⇧⌘D") : ShortcutTip("Enlarge window to split down"),
                    enabled: canSplitRows, action: { split(.rows) },
                    admitted: { workspace.zoomed == nil && workspace.canSplit(.rows, pane: pane.id) }))
            }
            if workspace.isPaneButtonVisible(.floatPane) {
                let wasFloating = floating
                commands.append(PaneHeaderCommand(id: floating ? .dockPane : .floatPane, symbol: "rectangle.on.rectangle", label: floating ? "Dock Pane" : "Float Pane",
                    toolTip: paneShortcutTooltip(floating ? "Dock Pane" : "Float Pane", actionID: "floatPane", fallback: "⌥⌘↩"),
                    enabled: canFloat, selected: floating, action: float,
                    admitted: { workspace.zoomed == nil && (workspace.floatingGroup(for: pane.id) != nil) == wasFloating && workspace.canToggleFloating(pane.id) }))
            }
        }
        if workspace.isPaneButtonVisible(.zoomPane) {
            let wasZoomed = zoomed
            commands.append(PaneHeaderCommand(id: zoomed ? .restorePane : .zoomPane, symbol: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", label: zoomed ? "Restore Pane" : "Zoom Pane",
                toolTip: paneShortcutTooltip(zoomed ? "Restore Pane" : "Zoom Pane", actionID: "zoomPane", fallback: "⇧⌘↩"),
                enabled: canZoom, action: zoom,
                admitted: { (workspace.zoomed == pane.id) == wasZoomed && workspace.canZoom(pane.id) }))
        }
        if floating, !zoomed, workspace.isPaneButtonVisible(.minimizeFloating) {
            commands.append(PaneHeaderCommand(id: .minimizeFloating, symbol: WorkspacePaneHeaderButton.minimizeFloating.symbol, label: "Minimize Floating Window",
                toolTip: paneShortcutTooltip("Minimize Floating Window", actionID: "minimizeFloating", fallback: "⌥⌘M"),
                enabled: true, action: { workspace.focus(pane.id); workspace.toggleMinimizeFloating() },
                admitted: { workspace.floatingGroup(for: pane.id) != nil }))
        }
        if workspace.isPaneButtonVisible(.closePane) {
            commands.append(PaneHeaderCommand(id: .closePane, symbol: "xmark", label: "Close Pane",
                toolTip: paneShortcutTooltip("Close Pane", actionID: "closePane", fallback: "⌘W"),
                enabled: canClose, action: close,
                admitted: { workspace.canClosePaneControl(pane.id) }))
        }
        return commands
    }
}

private struct FloatingBackdropShadow:ViewModifier {
    let native:Bool
    @ViewBuilder func body(content:Content)->some View {
        if native {content}
        else {content.shadow(color:.black.opacity(0.14),radius:16,y:5)}
    }
}

private struct DividerHandle: NSViewRepresentable {
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @Environment(\.workspaceWindowActive) private var active
    @Environment(\.colorScheme) private var colorScheme
    var axis: SplitAxis, onDrag: (CGFloat) -> CGFloat
    var onDoubleClick: (() -> Void)?
    var groupID: UUID?
    var paneStyle: WorkspacePaneStyle
    var geometryRevision: UInt64
    init(axis: SplitAxis, groupID: UUID? = nil, paneStyle: WorkspacePaneStyle = .comfortable, geometryRevision: UInt64 = 0, onDrag: @escaping (CGFloat) -> CGFloat, onDoubleClick: (() -> Void)? = nil) {
        self.axis = axis; self.groupID = groupID; self.paneStyle = paneStyle; self.geometryRevision = geometryRevision; self.onDrag = onDrag; self.onDoubleClick = onDoubleClick
    }
    func makeNSView(context: Context) -> DividerView {
        let view = DividerView(axis: axis, onDrag: onDrag)
        view.onDoubleClick = onDoubleClick
        view.groupID = groupID
        view.paneStyle = paneStyle
        view.geometryRevision = geometryRevision
        return view
    }
    func updateNSView(_ view: DividerView, context: Context) {
        view.groupID = groupID; view.paneStyle = paneStyle; view.geometryRevision = geometryRevision; view.onDrag = onDrag; view.onDoubleClick = onDoubleClick
        view.separator = paneStyle == .compact || groupID != nil ? WorkspaceMaterialRecipes.compactDivider(appearance:interfaceAppearance,dark:colorScheme == .dark,active:active,theme:selectedTheme):nil
    }
}

private final class DividerSeparatorView:NSView {
    override func hitTest(_ point:NSPoint)->NSView?{nil}
    override func isAccessibilityHidden()->Bool{true}
}

final class DividerView: NSView {
    let axis: SplitAxis
    var groupID: UUID?
    var onDrag: (CGFloat) -> CGFloat
    var onDoubleClick: (() -> Void)?
    private var previous: CGFloat?
    private var liveResizeHold: (hold: TerminalGridHold, token: UUID)?
    var paneStyle: WorkspacePaneStyle = .comfortable { didSet { if paneStyle != oldValue { cancelDrag() } } }
    var geometryRevision: UInt64 = 0 { didSet { if geometryRevision != oldValue { cancelDrag() } } }
    var separator:WorkspaceMaterialDivider? { didSet { needsLayout=true } }
    private let separatorPlane=DividerSeparatorView()
    private let separatorShape=CAShapeLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var applicationObserver: NSObjectProtocol?
    private var windowObserver: NSObjectProtocol?

    init(axis: SplitAxis, onDrag: @escaping (CGFloat) -> CGFloat) {
        self.axis = axis; self.onDrag = onDrag
        super.init(frame: .zero)
        wantsLayer=true;separatorPlane.wantsLayer=true;addSubview(separatorPlane)
        separatorPlane.layer?.addSublayer(separatorShape)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize panes")
        applicationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApplication.shared, queue: .main
        ) { [weak self] _ in self?.cancelDrag() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    deinit {
        if let hold = liveResizeHold { hold.hold.endLiveResize(hold.token) }
        if let applicationObserver { NotificationCenter.default.removeObserver(applicationObserver) }
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
    }
    private func endLiveResizeHold() {
        guard let hold = liveResizeHold else { return }
        liveResizeHold = nil
        hold.hold.endLiveResize(hold.token)
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { cancelDrag() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if superview != nil, newSuperview !== superview { cancelDrag() }
        super.viewWillMove(toSuperview: newSuperview)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
        if let window {
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in self?.cancelDrag() }
        }
    }
    override func viewDidHide() { super.viewDidHide(); cancelDrag() }
    private func cancelDrag() {
        previous = nil
        hovering = false
        endLiveResizeHold()
        needsDisplay = true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .columns ? .resizeLeftRight : .resizeUpDown)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func layout() {
        super.layout()
        CATransaction.begin();CATransaction.setDisableActions(true);defer{CATransaction.commit()}
        separatorPlane.frame=bounds;separatorPlane.isHidden=separator == nil
        guard let separator else{return}
        separatorPlane.layer?.compositingFilter=separator.paint.compositingFilter
        separatorShape.fillColor=separator.paint.color.cgColor;separatorShape.opacity=Float(separator.paint.opacity)
        separatorShape.frame=separatorPlane.bounds
        let b=separatorPlane.bounds,w=separator.width,o=separator.offset
        // Odd physical-pixel strokes sit to the right/below the split, matching
        // the native half-point inactive boundary instead of blurring two pixels.
        let scale=window?.backingScaleFactor ?? 1
        let x=(b.midX*scale-floor(w*scale/2)).rounded()/scale
        let y=(b.midY*scale-ceil(w*scale/2)).rounded()/scale
        let line=axis == .columns ? NSRect(x:x+o,y:b.minY,width:w,height:b.height):NSRect(x:b.minX,y:y+o,width:b.width,height:w)
        separatorShape.path=CGPath(rect:line,transform:nil)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        NSColor.white.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: axis == .rows ? 24 : 0, dy: axis == .columns ? 24 : 0),
                     xRadius: 3, yRadius: 3).fill()
    }
    private func position(_ event: NSEvent) -> CGFloat {
        // The handle itself moves during resizing; window coordinates stay stable.
        axis == .columns ? event.locationInWindow.x : -event.locationInWindow.y
    }
    override func mouseDown(with event: NSEvent) {
        endLiveResizeHold()
        if event.clickCount == 2, let onDoubleClick {
            previous = nil
            onDoubleClick()
            window?.contentView?.layoutSubtreeIfNeeded()
            return
        }
        previous = position(event)
        if let model = (window as? WorkspaceWindow)?.model, !model.smoothTerminalResizing {
            let hold = model.terminalGridHold
            liveResizeHold = (hold, hold.beginLiveResize())
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let previous else { return }
        let current = position(event)
        // Do not consume overshoot at a clamped edge, or reversals lose the grip anchor.
        let applied = onDrag(current - previous)
        self.previous = previous + applied
        // Commit SwiftUI's pending frames in this event, not after a batch of mouse moves.
        if applied != 0 { window?.contentView?.layoutSubtreeIfNeeded() }
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        previous = nil
        endLiveResizeHold()
    }
}

private struct WindowShortcutHintAttacher: NSViewRepresentable {
    let monitor: TabShortcutHintMonitor
    func makeNSView(context: Context) -> AttacherView {
        let view = AttacherView()
        view.monitor = monitor
        return view
    }
    func updateNSView(_ view: AttacherView, context: Context) {
        view.monitor = monitor
        view.monitor?.attach(to: view.window)
    }
    final class AttacherView: NSView {
        weak var monitor: TabShortcutHintMonitor?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            monitor?.attach(to: window)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

struct RightClickMenuCatcher: NSViewRepresentable {
    var makeMenu: (() -> NSMenu?)?
    /// A menu for pressing and holding (with `primary` run by a plain click).
    var holdMenu: (() -> NSMenu?)? = nil
    var primary: (() -> Void)? = nil
    init(makeMenu: (() -> NSMenu?)?, holdMenu: (() -> NSMenu?)? = nil, primary: (() -> Void)? = nil) {
        self.makeMenu = makeMenu; self.holdMenu = holdMenu; self.primary = primary
    }
    func makeNSView(context: Context) -> RightClickMenuCatcherView {
        let view = RightClickMenuCatcherView()
        updateNSView(view, context: context)
        return view
    }
    func updateNSView(_ view: RightClickMenuCatcherView, context: Context) {
        view.makeMenu = makeMenu; view.holdMenu = holdMenu; view.primary = primary
    }
}

final class RightClickMenuCatcherView: NSView {
    var makeMenu: (() -> NSMenu?)?
    var holdMenu: (() -> NSMenu?)?
    var primary: (() -> Void)?
    /// Open the New Tab menu 0.3–0.4 s into a press.
    static let holdDelay: TimeInterval = 0.35
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point), makeMenu != nil || holdMenu != nil else { return nil }
        guard let event = NSApp?.currentEvent else { return nil }
        let control = event.modifierFlags.contains(.control)
        let isContext = makeMenu != nil && (event.type == .rightMouseDown || event.type == .rightMouseUp ||
            ((event.type == .leftMouseDown || event.type == .leftMouseUp) && control))
        let isHold = holdMenu != nil && !control && (event.type == .leftMouseDown || event.type == .leftMouseUp)
        return isContext || isHold ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { holdMenu != nil }
    override func menu(for event: NSEvent) -> NSMenu? {
        makeMenu?()
    }
    override func rightMouseDown(with event: NSEvent) {
        if let menu = makeMenu?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = makeMenu?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else if holdMenu != nil {
            trackHold(event)
        } else {
            super.mouseDown(with: event)
        }
    }
    /// A release inside before the delay is a click; holding opens the menu under
    /// the button, left-aligned with its wash; a release outside does nothing.
    private func trackHold(_ down: NSEvent) {
        guard let window else { return }
        let deadline = Date().addingTimeInterval(Self.holdDelay)
        var location = down.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: deadline, inMode: .eventTracking, dequeue: true) {
            location = next.locationInWindow
            guard next.type == .leftMouseUp else { continue }
            if bounds.contains(convert(location, from: nil)) { primary?() }
            return
        }
        guard bounds.contains(convert(location, from: nil)), let menu = holdMenu?() else {
            _ = window.nextEvent(matching: [.leftMouseUp])
            return
        }
        ShortcutToolTipController.shared.dismiss()
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX - 12.5, y: isFlipped ? bounds.midY + 13 : bounds.midY - 13), in: self)
    }
    override func isAccessibilityElement() -> Bool { false }
}

/// The second line of a tab row in the priority activity view.
struct TabActivityDetail: Equatable {
    static let rowHeight: CGFloat = 46
    let session: String
    let age: String
    /// Build 1853: a blocked row reads "Waiting for you" instead of its session, and a
    /// working row carries the working dots on its title line.
    var state: ProgramActivityState? = nil
    var line: String { state == .blocked ? L("Waiting for you") : session }
    /// the compact age: "now", then minutes, hours, days.
    static func age(since: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86400)d"
    }
}

struct ActivityPriorityGroup {
    struct Row { let session: WorkspaceModel; let tab: WorkspaceTab; let detail: TabActivityDetail }
    let state: ProgramActivityState
    let title: String
    let rows: [Row]
    /// A stable identity for the group header.
    var id: UUID { UUID(uuidString: ["8b1b0b5e-0001-4000-8000-000000000001", "8b1b0b5e-0002-4000-8000-000000000002", "8b1b0b5e-0003-4000-8000-000000000003", "8b1b0b5e-0004-4000-8000-000000000004"][WorkspaceModel.activityPriorityGroups.firstIndex { $0.state == state } ?? 0])! }
}

/// A tab row's Close control: Build 1758 gives it a 20 pt circular wash, a
/// foreground glyph and a "Close Tab" tip while the pointer is on it.
struct TabCloseButton: View {
    /// Build 1758 (pixel-matched in both tab styles): xmark 10 pt medium, centred
    /// 17.5 pt in from the row's trailing edge.
    static let symbolSize: CGFloat = 10
    static let symbolWeight: Font.Weight = .medium
    static let trailingInset: CGFloat = 5.75
    static let hoverWashOpacity = 0.075
    let theme: TerminalTheme
    var tipEnabled = true
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: Self.symbolSize, weight: Self.symbolWeight))
                .foregroundStyle(hovering ? theme.chromeInk : theme.chromeIcon)
                .frame(width: 22, height: 22)
                // Baseline: 7.5 % of the chrome ink (same-point captures: (220,217,224) over a (233,230,237) row).
                .background(Circle().fill(theme.chromeInk.opacity(hovering ? Self.hoverWashOpacity : 0)).frame(width: 20, height: 20))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .resetHoverOnInterruption($hovering)
        .onChange(of: tipEnabled) { _, enabled in if !enabled { hovering = false } }
        .shortcutTip(ShortcutTip("Close Tab"), shape: NSSize(width: 20, height: 20), enabled: tipEnabled)
        .accessibilityLabel("Close Tab")
    }
}

/// Brightens a hovered chrome icon; otherwise the inherited style shows.
private struct ChromeHoverTint: ViewModifier {
    let color: Color?
    func body(content: Content) -> some View {
        if let color { content.foregroundStyle(color) } else { content }
    }
}

/// How a chrome icon answers the pointer. Build 1758 gives toolbar and pane
/// header controls a circular wash, leaves footer and session-header icons
/// bare, and brightens every hovered icon to the theme foreground.
enum ChromeHoverStyle: Equatable {
    case roundedRect
    case circle(diameter: CGFloat, opacity: Double)
    case plain
}

struct ChromeButton: View {
    var symbol: String, label: String, size: CGFloat = 12
    var weight: Font.Weight = .medium
    var hitSize: CGFloat?
    var selected: Bool = false
    var tip: ShortcutTip? = nil
    var tipEnabled: Bool = true
    var hover: ChromeHoverStyle = .roundedRect
    var contextMenu: (() -> NSMenu?)? = nil
    var holdMenu: (() -> NSMenu?)? = nil
    /// Turns the glyph (rotate one chevron rather than swapping symbols).
    var rotation: Double = 0
    var action: () -> Void
    @State private var hovering = false
    @Environment(\.chromeHoverForeground) private var hoverForeground
    init(
        _ symbol: String,
        _ label: String,
        size: CGFloat = 12,
        weight: Font.Weight = .medium,
        hitSize: CGFloat? = nil,
        selected: Bool = false,
        hover: ChromeHoverStyle = .roundedRect,
        tip: ShortcutTip? = nil,
        tipEnabled: Bool = true,
        contextMenu: (() -> NSMenu?)? = nil,
        holdMenu: (() -> NSMenu?)? = nil,
        rotation: Double = 0,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.label = label
        self.size = size
        self.weight = weight
        self.hitSize = hitSize
        self.selected = selected
        self.tip = tip
        self.tipEnabled = tipEnabled
        self.hover = hover
        self.contextMenu = contextMenu
        self.holdMenu = holdMenu
        self.rotation = rotation
        self.action = action
    }
    private var frameSize: CGFloat { hitSize ?? size + 9 }
    private var tipShape: NSSize? {
        if case .circle(let diameter, _) = hover { return NSSize(width: diameter, height: diameter) }
        return nil
    }
    @ViewBuilder private var hoverBackground: some View {
        switch hover {
        case .roundedRect:
            RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(selected ? 0.12 : hovering ? 0.07 : 0))
        case .circle(let diameter, let opacity):
            Circle().fill((hoverForeground ?? .primary).opacity(selected ? max(opacity, 0.12) : hovering ? opacity : 0))
                .frame(width: diameter, height: diameter)
        case .plain:
            Color.clear
        }
    }
    var body: some View {
        Button(action: action) {
            FugueSymbolImage(name: symbol, size: size, weight: weight)
                .rotationEffect(.degrees(rotation))
                .modifier(ChromeHoverTint(color: hover != .roundedRect && (hovering || selected) ? (hoverForeground ?? .primary) : nil))
                .frame(width: frameSize, height: frameSize)
                .background(hoverBackground)
                .contentShape(Rectangle())
        }
            .buttonStyle(.plain).onHover { hovering = $0 }
            .resetHoverOnInterruption($hovering)
            .onChange(of: tipEnabled) { _, enabled in if !enabled { hovering = false } }
            .background(WindowMovementGuard(active: hovering))
            // A toggled-on control keeps its tip; its caller names the way back (Hide Activity).
            .shortcutTip(tip ?? ShortcutTip(label), shape: tipShape, enabled: tipEnabled)
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .overlay {
                if contextMenu != nil || holdMenu != nil {
                    RightClickMenuCatcher(makeMenu: contextMenu, holdMenu: holdMenu, primary: action).accessibilityHidden(true)
                }
            }
    }
}

/// Build 1853 marks a working program with three 3 pt dots, 5.5 pt apart, lit in turn.
/// Core Animation runs the cycle in the render server. A SwiftUI-driven cycle (`TimelineView`)
/// updated the view graph 30 times a second, and each update re-laid out the whole window.
struct WorkingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.self) private var environment
    let color: Color
    var paused: Bool = false
    static let width: CGFloat = 14
    static let period: CFTimeInterval = 0.9

    var body: some View {
        WorkingDotsLayer(color: color.resolve(in: environment).cgColor, animating: !(reduceMotion || paused))
            .frame(width: Self.width, height: 10)
    }

    /// Dot `index`'s opacity at `phase` (0..<1) of the cycle; a paused row shows phase 0.
    static func opacity(index: Int, phase: Double) -> Double {
        0.3 + 0.7 * max(0, cos((phase - Double(index) / 3) * 2 * .pi))
    }
}

private struct WorkingDotsLayer: NSViewRepresentable {
    let color: CGColor
    let animating: Bool
    func makeNSView(context: Context) -> WorkingDotsView { WorkingDotsView() }
    func updateNSView(_ view: WorkingDotsView, context: Context) { view.update(color: color, animating: animating) }
}

final class WorkingDotsView: NSView {
    static let animationKey = "fugue.workingDots"
    private static let samples = 36
    let dots: [CALayer] = (0..<3).map { _ in CALayer() }
    private(set) var isAnimating = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (index, dot) in dots.enumerated() {
            dot.cornerRadius = 1.5
            dot.opacity = Float(WorkingDots.opacity(index: index, phase: 0))
            layer?.addSublayer(dot)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Re-adds the cycle if AppKit dropped it while the view was out of a window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isAnimating, window != nil else { return }
        for (index, dot) in dots.enumerated() where dot.animation(forKey: Self.animationKey) == nil {
            dot.add(Self.cycle(index: index), forKey: Self.animationKey)
        }
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 3, gap: CGFloat = 2.5
        let x = (bounds.width - 3 * side - 2 * gap) / 2, y = (bounds.height - side) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(x: x + CGFloat(index) * (side + gap), y: y, width: side, height: side)
        }
        CATransaction.commit()
    }

    func update(color: CGColor, animating: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for dot in dots { dot.backgroundColor = color }
        CATransaction.commit()
        guard animating != isAnimating else { return }
        isAnimating = animating
        for (index, dot) in dots.enumerated() {
            if animating {
                dot.add(Self.cycle(index: index), forKey: Self.animationKey)
            } else {
                dot.removeAnimation(forKey: Self.animationKey)
            }
        }
    }

    /// One dot's repeating cycle, offset so every working tab's dots light in step.
    static func cycle(index: Int, now: Date = Date()) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = (0...samples).map { WorkingDots.opacity(index: index, phase: Double($0) / Double(samples)) }
        animation.keyTimes = (0...samples).map { NSNumber(value: Double($0) / Double(samples)) }
        animation.duration = WorkingDots.period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.timeOffset = now.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: WorkingDots.period)
        return animation
    }
}

/// Build 1853: a tab row's only trailing status is the working dots; other states mark
/// the program tile instead (`UnseenStatusDot`) until the tab has been seen. Work the agent
/// started that runs while its own turn is over or on hold (Claude Code waiting on its
/// subagents, shells left running after its turn) shows the same dots, as in Fugue Agents; only
/// the accessibility label says so.
private struct StatusDot: View {
    @ObservedObject var pane: TerminalPane
    let color: Color
    var paused: Bool = false
    var body: some View {
        if pane.isWorking {
            WorkingDots(color: color, paused: paused)
                .accessibilityElement()
                .accessibilityLabel(Self.backgroundLabel(pane.backgroundPhase).map { Text($0) } ?? Text("Working"))
        }
    }

    /// What the dots stand for when only background work keeps the tab working.
    static func backgroundLabel(_ phase: BackgroundWorkPhase?) -> String? {
        switch phase {
        case .waitingForAgents: return L("Waiting for background agents")
        case .turnEnded: return L("Background work running after the turn")
        case .alongside, nil: return nil
        }
    }
}

/// the mark for a Blocked, Done or Error report the user has not seen, on the program tile's
/// top-right corner. Drawn only while the tab is out of view and the report unseen.
struct UnseenStatusDot: View {
    @ObservedObject var pane: TerminalPane
    let side: CGFloat
    let dark: Bool
    var body: some View {
        if pane.unseenStatus != nil {
            // Measured at 2x: the dot's centre is 7 pt right of and 5 pt above the 18 pt
            // tile's centre, so it covers the tile's top-right corner.
            UnseenReportDot(dark: dark, failed: pane.unseenStatus?.state == 4)
                .position(x: side / 2 + 7 * side / 18, y: side / 2 + 1 - 5 * side / 18)
                .frame(width: side, height: side)
                .allowsHitTesting(false).accessibilityLabel(pane.unseenStatus?.stateLabel ?? "")
        }
    }
}

/// the unseen-report dot, the same on a tab's tile and on the Activity eye. Fitted to a 2x
/// capture in light mode: a 7 pt blue disc lit from the top ((103,134,205) near the top,
/// (81,118,198) in the middle, (69,106,186) near the bottom) inside a darker 0.75 pt edge
/// (64,97,171); a 1 pt white rim; a faint 1 pt ring around that and a shadow 1 pt below.
struct UnseenReportDot: View {
    let dark: Bool
    /// A failed report: the red dot (`TabAttention.failedFill`). Blocked and done share the blue.
    var failed = false
    static let diameter: CGFloat = 7
    static let rim: CGFloat = 1
    /// The disc and its rim; the faint ring and the shadow fall outside.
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
        .accessibilityHidden(true)
    }
}

private struct WindowControls: NSViewRepresentable {
    let center: NSPoint
    func makeNSView(context: Context) -> TrafficLightHost { TrafficLightHost() }
    func updateNSView(_ view: TrafficLightHost, context: Context) {
        view.center = center; view.attachAndPosition()
    }
}

private final class TrafficLightHost: NSView {
    var center = NSPoint(x: 23, y: 23)
    private var observed: [NSButton] = []
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var positioning = false
    private var positioningRetryScheduled = false
    /// AppKit's own x for each button, read before this view first moves them.
    private var nativeButtonX: [CGFloat]?
    /// The theme frame's title bar height before this view raised it to the toolbar row.
    private var nativeTitlebarHeight: NSNumber?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachAndPosition()
        DispatchQueue.main.async { [weak self] in self?.attachAndPosition() }
    }
    override func layout() {
        super.layout()
        attachAndPosition()
    }
    func attachAndPosition() {
        guard !positioning else {
            // A theme widget may normalize its size during setFrameOrigin.
            // Reconcile that nested notification once the current pass ends.
            if !positioningRetryScheduled {
                positioningRetryScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.positioningRetryScheduled = false
                    self?.attachAndPosition()
                }
            }
            return
        }
        guard let window, let root = window.contentView else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        guard buttons.count == 3 else { return }
        if nativeButtonX == nil { nativeButtonX = buttons.map(\.frame.minX) }
        if nativeTitlebarHeight == nil, let themeFrame = root.superview, themeFrame.responds(to: NSSelectorFromString("customTitlebarHeight")) {
            nativeTitlebarHeight = themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber
        }
        positioning = true
        defer { positioning = false }
        if observedWindow !== window || !zip(buttons, observed).allSatisfy({ $0 === $1 }) || observed.count != buttons.count {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            observed = buttons
            observedWindow = window
            for button in buttons {
                button.postsFrameChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: .main) {
                    [weak self] _ in self?.attachAndPosition()
                })
            }
            for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in self?.attachAndPosition()
                })
            }
        }

        // Keep standard window buttons inside their native NSTitlebarView so AppKit's
        // group rollover NSTrackingArea and Zoom/Tile menu tracking stay 100% aligned.
        if let titlebarView = buttons[0].superview, titlebarView !== self, titlebarView.window !== window {
            // Full screen moves the title bar into AppKit's own toolbar window, which slides in
            // from the top edge; there the buttons keep AppKit's layout. The raised title bar
            // height lifted them above that window, and converting this window's points into it
            // put them about a screen height above the display.
            if let themeFrame = root.superview, let native = nativeTitlebarHeight,
               (themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber) != native {
                themeFrame.setValue(native, forKey: "customTitlebarHeight")
                themeFrame.layoutSubtreeIfNeeded()
            }
            let groupOffsetSel = NSSelectorFromString("standardWindowButtonGroupOffset")
            if window.responds(to: groupOffsetSel),
               (window.value(forKey: "standardWindowButtonGroupOffset") as? NSValue)?.sizeValue != .zero {
                window.setValue(NSValue(size: .zero), forKey: "standardWindowButtonGroupOffset")
            }
            for (index, button) in buttons.enumerated() {
                let x = nativeButtonX?[index] ?? 7 + CGFloat(index) * 20
                let origin = NSPoint(x: x, y: (titlebarView.bounds.height - button.frame.height) / 2)
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
            return
        }
        if let titlebarView = buttons[0].superview, titlebarView !== self, let themeFrame = root.superview {
            let titlebarHeight = max(28.0, center.y * 2.0)
            var titlebarChanged = false
            let customHeightSel = NSSelectorFromString("customTitlebarHeight")
            let setCustomHeightSel = NSSelectorFromString("setCustomTitlebarHeight:")
            if themeFrame.responds(to: customHeightSel), themeFrame.responds(to: setCustomHeightSel) {
                let currentHeight = (themeFrame.value(forKey: "customTitlebarHeight") as? NSNumber)?.doubleValue
                if currentHeight != Double(titlebarHeight) {
                    themeFrame.setValue(titlebarHeight, forKey: "customTitlebarHeight")
                    titlebarChanged = true
                }
            }
            let groupOffsetSel = NSSelectorFromString("standardWindowButtonGroupOffset")
            let setGroupOffsetSel = NSSelectorFromString("setStandardWindowButtonGroupOffset:")
            if window.responds(to: groupOffsetSel), window.responds(to: setGroupOffsetSel) {
                let targetOffset = NSSize(width: center.x - 16.0, height: (titlebarHeight * 0.5) - center.y)
                let currentOffset = (window.value(forKey: "standardWindowButtonGroupOffset") as? NSValue)?.sizeValue
                if currentOffset != targetOffset {
                    window.setValue(NSValue(size: targetOffset), forKey: "standardWindowButtonGroupOffset")
                    titlebarChanged = true
                }
            }
            if titlebarChanged {
                themeFrame.layoutSubtreeIfNeeded()
                titlebarView.layoutSubtreeIfNeeded()
            }
            var buttonMoved = false
            for (index, button) in buttons.enumerated() {
                let rootPoint = NSPoint(
                    x: center.x + CGFloat(index) * 23.0,
                    y: root.isFlipped ? center.y : (root.bounds.height - center.y)
                )
                let targetCenter = titlebarView.convert(rootPoint, from: root)
                let origin = NSPoint(
                    x: targetCenter.x - button.frame.width * 0.5,
                    y: targetCenter.y - button.frame.height * 0.5
                )
                if abs(button.frame.origin.x - origin.x) > 0.001 || abs(button.frame.origin.y - origin.y) > 0.001 {
                    button.setFrameOrigin(origin)
                    buttonMoved = true
                }
            }
            if titlebarChanged || buttonMoved {
                let updateMouseTrackingSel = NSSelectorFromString("_updateMouseTracking")
                if themeFrame.responds(to: updateMouseTrackingSel) {
                    _ = themeFrame.perform(updateMouseTrackingSel)
                }
                titlebarView.updateTrackingAreas()
                for button in buttons {
                    button.updateTrackingAreas()
                }
                themeFrame.updateTrackingAreas()
            }
            return
        }

        for (index, button) in buttons.enumerated() {
            if button.superview !== self { button.removeFromSuperview(); addSubview(button) }
            let origin = NSPoint(x: center.x + CGFloat(index) * 23 - button.frame.width / 2, y: center.y - button.frame.height / 2)
            if button.frame.origin != origin { button.setFrameOrigin(origin) }
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

func processSymbol(_ name: String) -> String {
    let lower = name.lowercased()
    if lower.contains("git") { return "arrow.triangle.branch" }
    if lower.contains("node") || lower.contains("bun") { return "hexagon.fill" }
    if lower.contains("python") { return "chevron.left.forwardslash.chevron.right" }
    if CodingAgent.detect(programName: name) != nil { return "sparkle" }
    return "terminal"
}

extension Color { init(hex: UInt32) { self.init(nsColor: NSColor(rgb: hex)) } }

struct TransientOverlayFrameKey: PreferenceKey {
    static var defaultValue: [String: NSRect] = [:]
    static func reduce(value: inout [String: NSRect], nextValue: () -> [String: NSRect]) { value.merge(nextValue()) { $1 } }
}

struct SidebarActivityMorph: Equatable {
    let tab: UUID
    let toActivity: Bool
    let from: CGRect
    var target: CGRect?
    let token = UUID()
}

/// The selected sidebar row's frame in "workspace-tab-document", keyed by whether it is in
/// the Activity list.
struct SelectedSidebarRowKey: PreferenceKey {
    static let defaultValue: [Bool: CGRect] = [:]
    static func reduce(value: inout [Bool: CGRect], nextValue: () -> [Bool: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// Draws a row at `from`, then glides it to `target` (once known), height included.
struct SidebarRowGlide<Content: View>: View {
    let from: CGRect
    let target: CGRect?
    let animation: Animation
    @ViewBuilder let content: (CGFloat) -> Content
    @State private var settled = false
    var body: some View {
        let rect = settled ? (target ?? from) : from
        GeometryReader { geometry in
            let origin = geometry.frame(in: .named("workspace-tab-document")).origin
            content(rect.height)
                .frame(width: rect.width, height: rect.height, alignment: .topLeading)
                .offset(x: rect.minX - origin.x, y: rect.minY - origin.y)
        }
        .animation(animation, value: rect)
        .onAppear { DispatchQueue.main.async { settled = true } }
    }
}

enum SidebarActiveBranch: Int, Equatable {
    case sessions = 1
    case priorityActivity = 2
    case emptyFiltered = 3
}
