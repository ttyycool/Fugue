import AppKit
import FugueServerSettingsKit
import SwiftUI

private struct NewThreadContext: Identifiable {
    let id = UUID()
    let hostID: String
    let sessionID: String?
    let preset: DeckAgentPreset
}

@MainActor
private final class DeckAppController: ObservableObject {
    let store = DeckStore()
    /// Deck's own bundle and this Mac's server against the install on disk, after an update.
    private(set) lazy var installWatch = DeckInstallWatch(store: store, environment: .live())
    @Published var newThreadContext: NewThreadContext?
    @Published var showAddRemoteHost = false
    var fallbackWindow: NSWindow?

    func ensureWindowVisibleIfSwiftUISkip() {
        let hasMainWindow = NSApplication.shared.windows.contains { win in
            win.isVisible && win.frame.width > 500 && win.canBecomeKey
        }
        guard !hasMainWindow, fallbackWindow == nil else {
            if let existing = NSApplication.shared.windows.first(where: { $0.frame.width > 500 && $0.canBecomeKey }) {
                existing.makeKeyAndOrderFront(nil)
            }
            fallbackWindow?.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: DeckAppSceneView(controller: self))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1380, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Fugue Agents"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 960, height: 620)
        win.contentViewController = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        fallbackWindow = win
    }
}

@MainActor
private final class DeckAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let controller = DeckAppController()
    private var openURLListener: DeckOpenURLListener?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Pasted images are kept in memory now: the folder earlier versions saved them in goes,
        // and so do temporary files a quit Deck had not deleted yet.
        DispatchQueue.global(qos: .utility).async {
            DeckAttachments.removeLegacyStore()
            DeckPasteTempFiles.purge()
            DeckImageCopy.purgeOldFiles()
        }
        NSApplication.shared.setActivationPolicy(.regular)
        // A Deck that reopened itself after an update while the user was elsewhere stays behind.
        if !DeckSelfReopen.launchedInBackground { NSApplication.shared.activate(ignoringOtherApps: true) }
        controller.installWatch.start()
        // "Fugue Agents.app" beside Fugue.app in Applications: this app may be the first program of
        // the install to start after an update.
        DeckLauncherInstaller.runSoon(app: DeckLocalServer.containingFugueApp())
        // `fugue open URL` and `fugue browser ...` from the terminals drive Deck's side panel.
        let store = controller.store
        let listener = DeckOpenURLListener(
            browserHandler: { line in
                let windowShown = await MainActor.run {
                    NSApplication.shared.windows.contains {
                        $0.isVisible && $0.frame.width > 500 && $0.canBecomeMain
                    }
                }
                return await DeckBrowserManager.shared.handleCommandJSON(line, store: store, windowShown: windowShown)
            },
            handler: { request in
                await MainActor.run {
                    let windowShown = NSApplication.shared.windows.contains {
                        $0.isVisible && $0.frame.width > 500 && $0.canBecomeMain
                    }
                    return store.openURLFromTerminal(request.url, reuseKey: request.id, blockID: request.blockID, windowShown: windowShown)
                }
            }
        )
        if listener.start() {
            openURLListener = listener
        } else {
            NSLog("FugueDeck: fugue open is not available (\(DeckOpenURLListener.defaultPath) is taken)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.controller.ensureWindowVisibleIfSwiftUISkip()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            controller.ensureWindowVisibleIfSwiftUISkip()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        openURLListener?.stop()
        controller.store.shutdownAllTransports()
    }
}

/// Fugue Agents › 设置…, with the gear the Terminal gives Fugue › Settings… on macOS 26
/// (`AppMenuController.giveSettingsItemItsIcon`): macOS 26 shows icons beside menu items and
/// gives none to a title of our own wording. Earlier macOS shows no icons in this menu.
struct DeckSettingsMenuLabel: View {
    static let title = "设置…"
    static let symbolName = "gearshape"
    static var showsIcon: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    var body: some View {
        if Self.showsIcon {
            Label(Self.title, systemImage: Self.symbolName)
        } else {
            Text(Self.title)
        }
    }
}

/// Fugue Agents › 更新 Fugue Server…, where the Terminal has Fugue › Update Fugue Server…
/// (`AppMenuController.refreshInstallCatchUpItems`): there only while this Mac's server waits for
/// its update, also after the notice was closed. It does what the notice's button does.
struct DeckServerUpdateMenuItem: View {
    static let title = "更新 Fugue Server…"
    let watch: DeckInstallWatch

    var body: some View {
        if watch.offersServerUpdate {
            Button(Self.title) { Task { await watch.updateServerNow() } }
        }
    }
}

@main
public struct FugueDeckApp: App {
    @NSApplicationDelegateAdaptor(DeckAppDelegate.self) private var appDelegate

    public init() {
        // Opened from the disk image: ask to move to Applications before the delegate makes the
        // store, which starts and connects to this Mac's server.
        Self.moveToApplicationsIfNeeded()
        Self.forgetLaunchingTerminal()
        // Deck talks over sockets (Fugue's control sockets, its own `deck.sock`, fugue-server):
        // a peer that hangs up first must fail that write, not end Deck with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        // The server settings speak Deck's language.
        ServerSettingsLocalization.language = .simplifiedChinese
    }

    static func moveToApplicationsIfNeeded() {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        ApplicationsInstallPrompt.runIfNeeded(program: .deck, isDebugBuild: debug, language: { .simplifiedChinese })
    }

    /// Deck is not inside any terminal. Started from a Fugue tab (`open` keeps the shell's
    /// environment), it inherited that tab's `FUGUE_PANE` / `FUGUE_SESSION` and handed them to
    /// every agent it starts: a Codex conversation in Deck then took that tab for its own, and
    /// its tab naming renamed the user's tab. The app socket (`FUGUE_SOCKET`) stays.
    static func forgetLaunchingTerminal() {
        for key in ["FUGUE_PANE", "FUGUE_BLOCK", "FUGUE_SESSION"] { unsetenv(key) }
    }

    public var body: some Scene {
        let controller = appDelegate.controller
        Window("Fugue Agents", id: "main") {
            DeckAppSceneView(controller: controller)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1380, height: 860)
        .commands {
            CommandGroup(after: .appInfo) {
                DeckServerUpdateMenuItem(watch: controller.installWatch)
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("打开 Fugue 终端") { DeckLocalServer.openFugueTerminal() }
            }
            // Fugue Agents › Settings… (⌘,): Deck's own preferences (General) plus the server-level
            // settings of this Mac's server, in a window that looks and behaves like the Terminal's
            // Settings window.
            CommandGroup(replacing: .appSettings) {
                Button { DeckSettingsWindow.shared.show(store: controller.store) } label: { DeckSettingsMenuLabel() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button("新建 Tab") {
                    _ = controller.store.createNewTabInCurrentSession()
                }
                .keyboardShortcut("t", modifiers: .command)

                Button("新建 Session") {
                    _ = controller.store.createNewSession(hostID: controller.store.effectiveComposerHostID)
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("新建 Agent 对话") {
                    _ = controller.store.createNewTabInCurrentSession()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("关闭标签") {
                    if let pending = controller.store.activePendingTab {
                        controller.store.closePendingTab(id: pending.id)
                    } else {
                        NSApp.keyWindow?.performClose(nil)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)

                Button("命令面板") {
                    controller.store.modelPickerOpen = false
                    controller.store.commandPaletteOpen.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("切换模型与 Agent") {
                    controller.store.commandPaletteOpen = false
                    controller.store.modelPickerOpen.toggle()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Button("连接远端 Fugue Server…") {
                    controller.showAddRemoteHost = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }

            CommandGroup(after: .sidebar) {
                Button("切换左侧边栏") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        controller.store.sidebarVisible.toggle()
                    }
                }
                .keyboardShortcut("b", modifiers: .command)

                // Fugue's Show Activity (⌘.), as the sidebar's eye.
                Button(DeckSidebarActivityCommand.title(shown: controller.store.sidebarShowsActivity)) {
                    controller.store.toggleSidebarActivity()
                }
                .keyboardShortcut(DeckSidebarActivityCommand.shortcut.keyboardShortcut)

                Button("切换底部终端抽屉") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        controller.store.bottomTerminalVisible.toggle()
                        if controller.store.bottomTerminalVisible {
                            Task { await controller.store.refreshActiveBlockDetails() }
                        }
                    }
                }
                .keyboardShortcut("j", modifiers: .command)

                Button("切换右侧 Diff 与文件面板") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        controller.store.inspectorVisible.toggle()
                    }
                }
                .keyboardShortcut("d", modifiers: .command)

                Button("切换右侧检查器（⌥⌘I）") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        controller.store.inspectorVisible.toggle()
                    }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Divider()

                Button("切换深色 / 浅色外观") {
                    controller.store.toggleTheme()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Divider()

                Button("上一个线程") {
                    controller.store.selectAdjacentThread(delta: -1)
                }
                .keyboardShortcut("[", modifiers: .command)

                Button("下一个线程") {
                    controller.store.selectAdjacentThread(delta: 1)
                }
                .keyboardShortcut("]", modifiers: .command)

                ForEach(1...9, id: \.self) { idx in
                    Button("切换到第 \(idx) 个线程") {
                        // With the model picker open, ⌘N picks its N-th row instead.
                        if controller.store.modelPickerOpen {
                            controller.store.pickModelByShortcut(idx)
                        } else {
                            controller.store.selectThreadByIndex(idx)
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(idx)")), modifiers: .command)
                }
            }
        }
    }
}

private struct DeckAppSceneView: View {
    @ObservedObject var controller: DeckAppController

    var body: some View {
        let store = controller.store
        let palette = DeckPalette.forDark(store.isDarkMode)

        DeckRootView(
            store: store,
            palette: palette,
            onNewThread: { hostID, sessID, preset in
                controller.store.beginDraft(hostID: hostID, cwd: nil, agent: preset, existingSessionID: sessID)
            },
            onAddRemoteHost: {
                controller.showAddRemoteHost = true
            }
        )
        .preferredColorScheme(store.isDarkMode ? .dark : .light)
        .background(DeckWindowConfigurator(isDark: store.isDarkMode, backgroundColor: palette.canvasBg))
        // After an update: "Fugue Agents 已更新" or "Fugue Server 更新已就绪", where the
        // Terminal shows its notices.
        .deckUpdateNotices(controller.installWatch, palette: palette)
        .frame(minWidth: 960, minHeight: 620)
        .sheet(item: $controller.newThreadContext) { ctx in
            NewThreadSheet(
                store: store,
                palette: palette,
                targetHostID: ctx.hostID,
                existingSessionID: ctx.sessionID,
                initialPreset: ctx.preset
            )
        }
        .sheet(isPresented: $controller.showAddRemoteHost) {
            AddRemoteHostSheet(store: store, palette: palette)
        }
        .onAppear {
            NSApp.appearance = NSAppearance(named: store.isDarkMode ? .darkAqua : .aqua)
            if !DeckSelfReopen.launchedInBackground { NSApplication.shared.activate(ignoringOtherApps: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            store.shutdownAllTransports()
        }
    }
}

/// Shows and hides the sidebar the way the terminal does. The sidebar stays anchored to the
/// window edge: shown, it is complete in its first frame; hidden, it is clipped away in place
/// (and fades) on the workspace spring while the conversation already has the whole width.
///
/// The column's own width changes in one step, so the conversation is laid out once at its
/// final width instead of re-wrapping its text on every frame of the animation.
private struct DeckSidebarColumn<Content: View>: View {
    let visible: Bool
    let width: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var present: Bool
    @State private var revealed: Bool

    init(visible: Bool, width: CGFloat, @ViewBuilder content: @escaping () -> Content) {
        self.visible = visible
        self.width = width
        self.content = content
        _present = State(initialValue: visible)
        _revealed = State(initialValue: visible)
    }

    var body: some View {
        Color.clear
            .frame(width: visible ? width : 0)
            .overlay(alignment: .leading) {
                if visible || present {
                    let shown = visible || revealed
                    content()
                        .frame(width: width, alignment: .leading)
                        .opacity(shown ? 1 : 0)
                        .frame(width: shown ? width : 0, alignment: .leading)
                        .clipped()
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                        .transition(.identity)
                }
            }
            .zIndex(1)
            .onChange(of: visible) { _, isVisible in
                guard let motion = DeckSidebarGeometry.motion, !isVisible else {
                    present = isVisible
                    revealed = isVisible
                    return
                }
                withAnimation(motion, completionCriteria: .logicallyComplete) {
                    revealed = false
                } completion: {
                    // Read the state, not the captured view value: the sidebar may be back by now.
                    if !revealed { present = false }
                }
            }
    }
}

public struct DeckRootView: View {
    @Bindable var store: DeckStore
    let palette: DeckPalette
    let onNewThread: (String, String?, DeckAgentPreset) -> Void
    let onAddRemoteHost: () -> Void

    @State private var composerFocusCount: Int = 0
    /// Where the model picker's trigger was when the picker opened: the picker stays there until
    /// it closes, whatever the trigger does meanwhile (it widens with the model's name, moves
    /// with a handoff banner or the composer's height).
    @State private var modelPickerAnchor: CGRect?
    /// The width the sidebar, the conversation and the side panel share.
    @State private var columnsWidth = DeckColumnsWidth()

    /// The window's content, where the model picker's trigger reports its frame.
    static let rootSpace = "deck.root"
    /// The picker's height: the same for every agent and model.
    static let modelPickerHeight: CGFloat = DeckModelPickerPopover.totalHeight

    /// Where the picker goes for a trigger at `trigger` in a window content of `size`: its right
    /// edge on the trigger's (further right where it would leave the window), above it, or below
    /// it when there is no room above (`.zero`: the trigger has not reported a frame).
    static func modelPickerPlacement(trigger: CGRect, in size: CGSize) -> (opensAbove: Bool, trailing: CGFloat, bottom: CGFloat, top: CGFloat) {
        let opensAbove = trigger == .zero || trigger.minY >= modelPickerHeight + 16
        // Beside a wide side panel the trigger is nearer the window's left edge than the picker
        // is wide: the picker then stays inside the window.
        let trailing = trigger == .zero ? 20 : max(8, min(size.width - trigger.maxX, size.width - DeckModelPickerPopover.width - 8))
        let bottom = opensAbove ? (trigger == .zero ? 80 : max(8, size.height - trigger.minY + 8)) : 0
        let top = opensAbove ? 0 : trigger.maxY + 8
        return (opensAbove, trailing, bottom, top)
    }

    private var widestInspector: CGFloat {
        DeckInspectorWidth.widest(inColumns: columnsWidth.value, sidebar: store.sidebarVisible ? store.sidebarWidth : 0)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 0) {
                // The sidebar takes exactly its width; its resize handle lies over its trailing
                // edge, with the line between it and the conversation on that edge.
                DeckSidebarColumn(
                    visible: store.sidebarVisible,
                    width: store.sidebarWidth
                ) {
                    DeckSidebarView(
                        store: store,
                        palette: palette,
                        onNewThread: onNewThread,
                        onAddRemoteHost: onAddRemoteHost
                    )
                    .frame(width: store.sidebarWidth)
                    .overlay(alignment: .trailing) {
                        DeckResizableDivider(
                            orientation: .vertical,
                            dimension: $store.sidebarWidth,
                            direction: 1,
                            range: 220...360,
                            palette: palette,
                            lineAlignment: .trailing,
                            onCommit: { store.persistLayoutDimensions() }
                        )
                    }
                }

                VStack(spacing: 0) {
                    DeckThreadHeaderView(store: store, palette: palette)

                    if let hero = store.draftHero {
                        // A new tab, a draft or nothing selected yet, as t3code's draft: the composer
                        // in the middle under what it asks, the agent and model chosen in it; sending
                        // starts the agent.
                        VStack(spacing: 0) {
                            Spacer(minLength: 24)
                            DeckDraftHeroHeadline(store: store, hostID: hero.hostID, cwd: hero.cwd, palette: palette)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 18)
                            DeckComposerView(
                                store: store,
                                palette: palette,
                                focusRequestCount: composerFocusCount
                            )
                            .frame(maxWidth: 820)
                            .zIndex(1)
                            Spacer(minLength: 24)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { composerFocusCount &+= 1 }
                        .onChange(of: store.selectedPendingTabID) { _, _ in composerFocusCount &+= 1 }
                    } else if store.centerMode == .terminal && store.activeThreadHasBottomTerminal {
                        DeckTerminalView(store: store, palette: palette, showHeader: true)
                    } else {
                        DeckConversationView(
                            store: store,
                            palette: palette,
                            onQuickLaunch: { preset in
                                store.beginDraft(
                                    hostID: store.effectiveComposerHostID,
                                    cwd: store.effectiveComposerCwd,
                                    agent: preset
                                )
                                composerFocusCount &+= 1
                            },
                            onOpenCommandPalette: {
                                store.commandPaletteOpen = true
                            },
                            onAddRemoteHost: onAddRemoteHost
                        )

                        if store.bottomTerminalVisible && store.activeThreadHasBottomTerminal {
                            DeckResizableDivider(
                                orientation: .horizontal,
                                dimension: $store.terminalHeight,
                                direction: -1,
                                range: 140...480,
                                palette: palette,
                                onCommit: { store.persistLayoutDimensions() }
                            )
                            DeckTerminalView(store: store, palette: palette, showHeader: true)
                                .frame(height: store.terminalHeight)
                        }
                    }

                    if store.showsBottomComposer {
                        DeckComposerView(
                            store: store,
                            palette: palette,
                            focusRequestCount: composerFocusCount
                        )
                        // The `@` / `/` list floats above the composer, over the conversation.
                        .zIndex(1)
                    }
                }
                .frame(minWidth: DeckInspectorWidth.conversationMinimum, maxWidth: .infinity)
                .background(palette.canvasBg)

                if store.inspectorVisible && store.hasActiveThread {
                    DeckResizableDivider(
                        orientation: .vertical,
                        // From the width shown: a narrow window shows less than was dragged to,
                        // and pulled against its limit there it does not forget the rest.
                        dimension: Binding(
                            get: { min(store.inspectorWidth, widestInspector) },
                            set: { if $0 < widestInspector || $0 > store.inspectorWidth { store.inspectorWidth = $0 } }
                        ),
                        direction: -1,
                        range: DeckInspectorWidth.minimum...widestInspector,
                        palette: palette,
                        onCommit: { store.persistLayoutDimensions() }
                    )
                    .background(palette.canvasBg)

                    // Before the conversation in the row's layout: it takes the width it was
                    // dragged to, or all that the conversation's narrowest leaves.
                    DeckInspectorView(store: store, palette: palette)
                        .frame(minWidth: DeckInspectorWidth.minimum, maxWidth: store.inspectorWidth)
                        .layoutPriority(1)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { columnsWidth.value = $0 }
            .background(palette.canvasBg)
            .ignoresSafeArea(.container, edges: .top)
            // The window's own chrome, where the terminal puts it whether or not the sidebar shows.
            .overlay(alignment: .topLeading) {
                DeckWindowControls(center: DeckWindowChromeGeometry.controlsCenter)
                    .frame(width: 100, height: DeckPalette.topChromeHeight)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(.container, edges: .top)
            }
            .overlay(alignment: .topLeading) {
                DeckChromeButton(
                    symbol: DeckSidebarSymbols.sidebarToggle,
                    help: store.sidebarVisible ? "收起侧边栏 (⌘B)" : "展开侧边栏 (⌘B)",
                    palette: palette
                ) {
                    // `DeckSidebarColumn` animates the sidebar by itself.
                    store.sidebarVisible.toggle()
                }
                .frame(width: 30, height: 26)
                .offset(x: DeckWindowChromeGeometry.sidebarToggleX, y: DeckWindowChromeGeometry.controlsCenter.y - 13)
                .ignoresSafeArea(.container, edges: .top)
            }

            if store.modelPickerOpen {
                // A click anywhere outside the picker closes it (and does nothing else).
                Color.black.opacity(0.001)
                    // The text views below set the I-beam through the clear layer; it is not text.
                    .deckArrowCursor()
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.12)) {
                            store.modelPickerOpen = false
                        }
                    }

                // At its trigger, wherever the composer is (at the bottom, or in the middle of a
                // new tab), placed once as it opens (`modelPickerAnchor`): nothing a pick changes
                // moves it.
                let trigger = modelPickerAnchor ?? store.modelPickerTriggerFrame
                let opensAbove = Self.modelPickerPlacement(trigger: trigger, in: .zero).opensAbove
                GeometryReader { geo in
                    let place = Self.modelPickerPlacement(trigger: trigger, in: geo.size)
                    DeckModelPickerPopover(store: store, palette: palette)
                        .frame(height: Self.modelPickerHeight)
                        .deckArrowCursor()
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: place.opensAbove ? .bottomTrailing : .topTrailing)
                        .padding(.trailing, place.trailing)
                        .padding(.bottom, place.bottom)
                        .padding(.top, place.top)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: opensAbove ? .bottomTrailing : .topTrailing)))
            }

            if store.commandPaletteOpen {
                DeckCommandPaletteView(
                    store: store,
                    palette: palette,
                    onNewThread: onNewThread,
                    onAddRemoteHost: onAddRemoteHost
                )
                .transition(.opacity)
            }

            // An image enlarged from the conversation or the composer, over everything else.
            ZStack {
                if let item = store.lightboxImage {
                    DeckImageLightbox(
                        item: item,
                        palette: palette,
                        onClose: { store.closeLightbox() },
                        onPreview: { source in
                            store.closeLightbox()
                            switch source {
                            case .file(let path): store.showPreview(.image(path: path))
                            case .web(let url): store.showPreview(.web(url))
                            case .pasted, .turn: break
                            }
                        },
                        onCopy: { store.copyImage(item.source) }
                    )
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.14), value: store.lightboxImage?.id)

            if let toast = store.toastMessage {
                HStack(spacing: 7) {
                    Image(systemName: store.toastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(store.toastIsWarning ? palette.amber : palette.green)
                    Text(toast)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fg)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.raisedBg.opacity(0.96), in: Capsule())
                .overlay(Capsule().stroke(palette.borderStrong, lineWidth: 1))
                .shadow(color: .black.opacity(palette.isDark ? 0.45 : 0.14), radius: 14, y: 4)
                .padding(.bottom, 22)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .coordinateSpace(name: Self.rootSpace)
        .onChange(of: store.modelPickerOpen, initial: true) { _, open in
            let frame = store.modelPickerTriggerFrame
            modelPickerAnchor = open && frame != .zero ? frame : nil
        }
        .onChange(of: store.activeThreadKey) { _, _ in
            composerFocusCount &+= 1
            store.revealPreviewOpenedMeanwhile()
        }
        .onChange(of: store.activeDraft?.id) { _, _ in
            composerFocusCount &+= 1
        }
        // A link opens in the side panel (a web address in the Preview's browser, a file path
        // in the Preview tab); ⌘-click sends a web address to the browser. A right-click opens
        // the link's menu (`DeckLinkClick`, `DeckLinkContextMenu`).
        .environment(\.openURL, store.linkOpenURLAction)
        .background(DeckLinkContextMenu(store: store))
        // A subagent's conversation, read-only, over the window.
        .environment(\.deckOpenSubagent, { [store] path, title in store.openSubagent(logPath: path, title: title) })
        .environment(\.deckSubagentLogs, store.activeSubagentLogs)
        .sheet(item: $store.openedSubagent) { ref in
            DeckSubagentTranscriptView(ref: ref, store: store, palette: palette, onClose: { store.openedSubagent = nil })
                .frame(minWidth: 680, idealWidth: 820, minHeight: 480, idealHeight: 700)
                .environment(\.openURL, store.linkOpenURLAction)
        }
        // Edit Host… on a remote host's header.
        .sheet(item: $store.editingRemoteHost) { host in
            AddRemoteHostSheet(store: store, palette: palette, editing: host)
        }
        // A new session's folder: missing on its host ("创建并打开" / "修改路径"), or typed for a
        // remote host ("输入路径…", `DeckHostFolders`).
        .sheet(item: $store.folderSheet) { sheet in
            DeckFolderSheetView(store: store, sheet: sheet, palette: palette)
        }
        // "Show in Terminal" with no Fugue Terminal app running: offer to open it.
        .alert(
            "Fugue Terminal 未运行",
            isPresented: Binding(
                get: { store.terminalAppMissingForReveal != nil },
                set: { if !$0 { store.terminalAppMissingForReveal = nil } }
            )
        ) {
            Button("打开 Fugue Terminal") { store.openTerminalAppAndReveal() }
            Button("取消", role: .cancel) { store.terminalAppMissingForReveal = nil }
        } message: {
            Text("这个终端在本机 fugue-server 上运行。打开 Fugue Terminal 后会在其中显示它。")
        }
    }
}
