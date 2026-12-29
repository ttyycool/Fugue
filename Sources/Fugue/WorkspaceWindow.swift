import AppKit
import SwiftUI
import Combine
import UserNotifications
import FugueControlProtocol

private final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

class WorkspaceWindow: NSWindow, NSWindowDelegate {
    private(set) var model: WorkspaceModel
    let chromeState: WorkspaceWindowChromeState
    let terminalInput = TerminalInputCoordinator()
    let cursorEffectOverlay = CursorEffectOverlayView()
    private(set) var workspaceHostingView: NSHostingView<WorkspaceView>!
    var onClose: ((WorkspaceWindow) -> Void)?
    /// Called while the window's sessions and panes are still open.
    var onWillClose: ((WorkspaceWindow) -> Void)?
    private var titleModelObservation: AnyCancellable?
    private var workspaceNameObservation:AnyCancellable?
    private var colorSchemeObservation: AnyCancellable?
    private var titlePaneObservation: AnyCancellable?
    private var cursorShaderObservation: AnyCancellable?
    private var titlePaneID: UUID?
    private var titleTabLabel: String?
    private var pointerPresentationFrame: NSRect?
    private var presentationFade: WindowOpacityTransition?
    func revealTabPresentation(animated: Bool) {
        presentationFade?.cancel(); presentationFade = nil
        // Zero-opacity ordering suppresses the native document geometry reveal
        // on this desktop. Keep a subpixel-alpha surface present for WindowServer.
        let initialOpacity: CGFloat = animated ? 0.001 : 1
        alphaValue = initialOpacity
        makeKeyAndOrderFront(nil)
        if animated {
            presentationFade = WindowOpacityTransition(window: self, from: initialOpacity, to: 1, duration: TabLiftGeometry.revealDuration) { [weak self] in self?.presentationFade = nil }
        }
    }
    func placeTabPresentation(_ placement: TabPresentationPlacement) {
        let frame = placement.frame(minimum: minSize)
        pointerPresentationFrame = frame
        setFrame(frame, display: false)
        pointerPresentationFrame = self.frame
    }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // First ordering would otherwise snap a pointer-positioned presentation
        // to the display edge. The released window may straddle it.
        if let target = pointerPresentationFrame {
            let pixel = 1 / backingScaleFactor
            if abs(frameRect.minX - target.minX) <= pixel, abs(frameRect.minY - target.minY) <= pixel,
               frameRect.size == target.size { return frameRect }
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }
    func windowWillMove(_ notification: Notification) { pointerPresentationFrame = nil }
    func windowWillStartLiveResize(_ notification: Notification) { pointerPresentationFrame = nil }
    override var contentMinSize: NSSize {
        get { super.contentMinSize }
        set {
            let minimum = model.minimumContentSize
            super.contentMinSize = NSSize(width: max(minimum.width, newValue.width),
                                          height: max(minimum.height, newValue.height))
        }
    }
    convenience init(directory: String, defaults: UserDefaults = .app, startShell: Bool = true, sessionStore: WorkspaceSessionStore? = nil, sessionRegistry: WorkspaceSessionRegistry? = nil) {
        self.init(model: WorkspaceModel(cwd: directory, defaults: defaults, startShell: startShell, sessionStore: sessionStore, sessionRegistry: sessionRegistry))
    }
    init(model: WorkspaceModel) {
        self.model = model
        self.chromeState = WorkspaceWindowChromeState(activeSession: model)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = "Fugue — \(model.workspaceName)"
        titleVisibility = .hidden; titlebarAppearsTransparent = true
        backgroundColor = .clear; isOpaque = false
        isReleasedWhenClosed = false; isRestorable = false
        acceptsMouseMovedEvents = true
        delegate = self
        terminalInput.window = self
        model.window = self
        let root = FlippedContentView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        let host = WorkspaceHostingView(rootView: WorkspaceView(chromeState: chromeState))
        // The recursive pane contract, not SwiftUI's transient chrome, owns window constraints.
        host.sizingOptions = []
        host.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        cursorEffectOverlay.frame = root.bounds
        cursorEffectOverlay.autoresizingMask = [.width, .height]
        root.addSubview(host)
        root.addSubview(cursorEffectOverlay)
        workspaceHostingView = host
        contentView = root
        bindModelObservations()
        center()
    }
    private func bindModelObservations() {
        cursorEffectOverlay.motionAllowed = { [weak model] in
            model?.motionEnabled ?? !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        cursorShaderObservation = model.$cursorShadersEnabled
            .combineLatest(model.$cursorShader)
            .sink { [weak self] enabled, choice in
                self?.syncCursorShaderOverlay(enabled: enabled, choice: choice)
            }
        titlePaneID = nil
        titlePaneObservation = nil
        titleModelObservation = model.$tabs.combineLatest(model.$selectedTab).sink { [weak self] tabs, selected in
            self?.observeTitle(tab: tabs.first { $0.id == selected })
        }
        workspaceNameObservation = model.$workspaceName.dropFirst().sink { [weak self] name in
            guard let self else { return }
            let pane = self.model.currentTab.flatMap { self.model.panes[$0.focused] }
            let path = pane.map { $0.abbreviatedPath($0.cwd) }
            self.updateTitle(program: pane?.title, displayPath: path, workspace: name)
        }
        observeTitle(tab: model.currentTab)
        // Materials, `Color.primary` and system controls in the window (command palette, session
        // page) follow the window's appearance, not the theme: a Dark scheme on a light system
        // left them light. `preferredColorScheme` does not reach this window (the SwiftUI host is
        // a subview).
        colorSchemeObservation = model.$colorScheme.sink { [weak self] scheme in
            let name: NSAppearance.Name? = scheme == .auto ? nil : scheme == .dark ? .darkAqua : .aqua
            if self?.appearance?.name != name { self?.appearance = name.flatMap(NSAppearance.init(named:)) }
        }
    }
    func setActiveSession(_ session: WorkspaceModel) {
        guard session !== model, !session.isClosed else { return }
        if let other = session.window as? WorkspaceWindow, other !== self {
            other.makeKeyAndOrderFront(nil)
            session.restoreTerminalFocus()
            return
        }
        let previous = model
        chromeState.capture(from: previous)

        previous.markStatusesSeen(in: previous.selectedTab)
        previous.showPalette = false
        previous.showActivity = false
        previous.showSessionPopup = false
        previous.showSidebarHostFilterPopover = false
        previous.dismissPathBrowser(restoringFocus: false)
        previous.tabDragging.clear()
        previous.updateWindowActivity(active: false)
        cursorEffectOverlay.resetContext()
        previous.window = nil

        self.model = session
        session.window = self
        if previous.showSettings {
            previous.transferSettingsState(to: session)
        } else {
            session.clearSettingsInputBlock()
        }
        session.markStatusesSeen(in: session.selectedTab)
        chromeState.apply(to: session, windowIsKey: isKeyWindow)

        bindModelObservations()
        session.refreshBackingGeometry()
        DispatchQueue.main.async { [weak session] in
            session?.restoreTerminalFocus()
        }
    }
    private func observeTitle(tab: WorkspaceTab?) {
        titleTabLabel = tab?.label
        let pane = tab.flatMap { model.panes[$0.focused] }
        if titlePaneID != pane?.id {
            titlePaneID = pane?.id
            titlePaneObservation = nil
            if let pane {
                // Published emits before storage changes; format the newly emitted directory.
                titlePaneObservation = pane.$title.combineLatest(pane.$cwd).sink { [weak self, weak pane] program, directory in
                    let displayPath = pane?.abbreviatedPath(directory)
                    self?.updateTitle(program: program, displayPath: displayPath)
                }
                return
            }
        }
        let path = pane.map { $0.abbreviatedPath($0.cwd) }
        updateTitle(program: pane?.title, displayPath: path)
    }
    private func updateTitle(program: String?, displayPath: String?, workspace: String? = nil) {
        let content: String
        if let label = titleTabLabel { content = label }
        else if let program, let displayPath {
            content = [program, displayPath].filter { !$0.isEmpty }.joined(separator: " ")
        } else { content = "Fugue" }
        title = "\(content) - \(workspace ?? model.workspaceName)"
    }
    /// The red button and Close Window ask first while a program in a session that ends with the
    /// window is busy, as closing a session does (not for sessions in a fugue-server, which go on). `close()` does not come here: the last session closing, the
    /// CLI and quitting have asked already or never ask.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !model.isClosed, isVisible, !model.busyPrograms(.window).isEmpty else { return true }
        model.requestClose(.window) { [weak self] in self?.close() }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        presentationFade?.cancel(); presentationFade = nil
        cursorEffectOverlay.stopAnimation(clearDrawable: false)
        onWillClose?(self)
        // A mirror window going leaves the others showing the sessions: nothing below ends them,
        // as server sessions only detach.
        model.sessionStore.leaveMirrorGroup()
        // Server-backed sessions survive frontend window closure (detach only);
        // local-PTY fallback sessions close with their window.
        for session in Array(model.sessionStore.sessions) {
            if session.outlivesItsWindow { session.detachAll() } else { session.closeAll() }
        }
        if !model.isClosed {
            if model.outlivesItsWindow { model.detachAll() } else { model.closeAll() }
        }
        titleModelObservation = nil; workspaceNameObservation = nil; colorSchemeObservation = nil; titlePaneObservation = nil; cursorShaderObservation = nil
        terminalInput.retire()
        onClose?(self)
    }
    func windowDidChangeBackingProperties(_ notification: Notification) { model.refreshBackingGeometry() }
    func windowDidBecomeKey(_ notification: Notification) {
        if attachedSheet == nil && NSApp.modalWindow == nil && !model.settingsPresentationPending {
            model.clearSettingsInputBlock()
        }
        model.updateWindowActivity(active: TerminalView.appIsActive())
        claimTerminalSizes()
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.model.isClosed, self.isKeyWindow, TerminalView.appIsActive() else { return }
            self.model.updateWindowActivity(active: true)
        }
    }
    /// The window made key is the one used last: terminals it shows that another client (a mirror
    /// window, the Web Shell) resized take this window's size back, as typing into them would.
    func claimTerminalSizes() {
        guard !model.isClosed, let tab = model.currentTab else { return }
        for id in tab.paneIDs { model.panes[id]?.claimServerResizedGrid() }
    }
    private func syncCursorShaderOverlay(enabled: Bool? = nil, choice: CursorShaderChoice? = nil) {
        let active = !model.isClosed && (enabled ?? model.cursorShadersEnabled)
        let targetChoice = choice ?? model.cursorShader
        if cursorEffectOverlay.shaderChoice != targetChoice {
            cursorEffectOverlay.shaderChoice = targetChoice
        }
        if cursorEffectOverlay.enabled != active {
            cursorEffectOverlay.enabled = active
        }
    }
    func chromeContextMenu(for event: NSEvent) -> NSMenu? {
        guard !model.isClosed, !model.settingsBlocksInput, !model.showPalette,
              model.pathBrowser == nil, model.error == nil,
              attachedSheet == nil, NSApp.modalWindow == nil,
              let root = contentView, root.bounds.width > 0, root.bounds.height > 0 else { return nil }
        let superPoint = root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var cursor = root.hitTest(superPoint)
        while let view = cursor {
            // Chrome buttons with their own menu (Baseline: Activity / Command Palette / New Tab
            // toggles) handle the click themselves instead of the sidebar background menu.
            if view is TerminalView || view is PaneHeaderView || view is NSTextField ||
               view is NSTextView || view is TabStripHostingView || view is NativeTabStripView ||
               view is RightClickMenuCatcherView {
                return nil
            }
            cursor = view.superview
        }
        let point = root.convert(event.locationInWindow, from: nil)
        let topY = root.isFlipped ? point.y : (root.bounds.height - point.y)
        guard point.x >= 0, point.x <= root.bounds.width, topY >= 0, topY <= root.bounds.height else { return nil }
        let inChrome: Bool
        switch model.tabStyle {
        case .left:
            inChrome = model.sidebarVisible && point.x <= model.sidebarWidth
        case .right:
            inChrome = model.sidebarVisible && point.x >= root.bounds.width - model.sidebarWidth
        case .above:
            inChrome = topY <= model.toolbarHeight
        }
        guard inChrome else { return nil }
        if model.showActivity { model.showActivity = false }
        return WorkspaceContextMenuBuilder.makeBackgroundMenu(model: model)
    }
    override func sendEvent(_ event: NSEvent) {
        let isMouseDown = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
        if isMouseDown || event.type == .keyDown || event.type == .flagsChanged {
            if isMouseDown, attachedSheet == nil, NSApp.modalWindow == nil {
                model.settingsPresentationPending = false
                model.clearSettingsInputBlock()
            }
            if isMouseDown, NSApp.activationPolicy() == .regular {
                if !TerminalView.appIsActive() {
                    NSApp.activate(ignoringOtherApps: true)
                }
                if !isKeyWindow {
                    makeKeyAndOrderFront(nil)
                }
            }
            if TerminalView.appIsActive(), isKeyWindow {
                model.updateWindowActivity(active: true)
                model.focusedPane?.view?.syncLiveApplicationActivityIfNeeded()
                (firstResponder as? TerminalView)?.syncLiveApplicationActivityIfNeeded()
            } else if isMouseDown {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.model.isClosed, TerminalView.appIsActive(), self.isKeyWindow else { return }
                    self.model.updateWindowActivity(active: true)
                }
            }
        }
        // Build 1853: a click outside the palette (or the sidebar's Change Session page)
        // dismisses it and still reaches whatever it lands on, toolbar buttons included.
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type), let root = contentView {
            model.dismissTransientOverlays(at: root.convert(event.locationInWindow, from: nil))
        }
        if event.type == .rightMouseDown ||
           (event.type == .leftMouseDown && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .control) {
            if let menu = chromeContextMenu(for: event), let root = contentView {
                NSMenu.popUpContextMenu(menu, with: event, for: root)
                return
            }
        }
        if event.type == .mouseMoved {
            let needsFocusHover = model.paneBehavior.focusFollowsMouse
            let needsCursorReset = NSEvent.pressedMouseButtons == 0
            if (needsFocusHover || needsCursorReset), let root = contentView {
                let superPoint = root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                let hitView = root.hitTest(superPoint)
                if needsFocusHover {
                    var cursor = hitView
                    while let view = cursor {
                        if let terminal = view as? TerminalView {
                            _ = terminal.handlePointerHoverForFocus(at: terminal.convert(event.locationInWindow, from: nil))
                            break
                        }
                        cursor = view.superview
                    }
                }
                if needsCursorReset {
                    TerminalView.resetChromeCursorIfNeeded(
                        in: self,
                        at: event.locationInWindow,
                        modifiers: event.modifierFlags,
                        precomputedHit: .resolved(hitView)
                    )
                }
            }
        }
        super.sendEvent(event)
    }
    @discardableResult override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        // AppKit may fall back to the window when a retained view refuses focus.
        // Reject stale requests before that fallback can displace the live pane.
        if let terminal = responder as? TerminalView, !terminal.presentationEligible { return false }
        if let field = responder as? QueryTextField, !field.presentationEligible() { return false }
        if let button = responder as? PaneHeaderButton, !button.presentationEligible { return false }
        let accepted=super.makeFirstResponder(responder)
        if accepted{
            model.shortcutController?.responderWillChange(in:windowNumber,to:firstResponder)
            if NSApp.isActive, isKeyWindow,
               let editor = firstResponder as? NSTextView,
               let context = editor.inputContext,
               NSTextInputContext.current !== context {
                context.activate()
            }
        }
        return accepted
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !model.isClosed, attachedSheet == nil, NSApp.modalWindow == nil else {
            return super.performKeyEquivalent(with: event)
        }
        if model.performNavigationKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class WorkspaceMenu: NSMenu {
    weak var shortcuts: ShortcutController?
    var navigationKeyEquivalent: ((NSEvent) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Native function-key matching ignores Shift, conflating focus with movement.
        if navigationKeyEquivalent?(event) == true { return true }
        shortcuts?.beginDefaultMenuFallback()
        defer{shortcuts?.endDefaultMenuFallback()}
        return super.performKeyEquivalent(with: event)
    }
}


/// The window's root SwiftUI host. SwiftUI misses hosted terminals along a one-point
/// seam at the window's middle row and claims the hit itself, so clicks and right-clicks
/// there did nothing. A hit the host would keep goes to a terminal found one point away.
final class WorkspaceHostingView: NSHostingView<WorkspaceView> {
    required init(rootView: WorkspaceView) { super.init(rootView: rootView) }
    @MainActor @preconcurrency required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === self else { return hit }
        for offset: CGFloat in [-1, 1] {
            if let terminal = super.hitTest(NSPoint(x: point.x, y: point.y + offset)) as? TerminalView,
               let parent = superview, terminal.bounds.insetBy(dx: 0, dy: -1).contains(terminal.convert(point, from: parent)) {
                return terminal
            }
        }
        return hit
    }
}
