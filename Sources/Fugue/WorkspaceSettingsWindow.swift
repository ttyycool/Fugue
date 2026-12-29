import AppKit
import Combine
import SwiftUI

/// The Terminal's Settings window: FugueSettingsUI's `SettingsWindow` (⌘W, ⌘F into the search
/// field), bound to the session it was opened from.
class WorkspaceSettingsWindow: SettingsWindow {
    weak var workspaceModel: WorkspaceModel?
    weak var settingsNavigation: SettingsNavigation?

    @discardableResult
    override func focusSearchField() -> Bool {
        contentView?.layoutSubtreeIfNeeded()
        settingsNavigation?.requestSearchFocus()
        if let root = contentView, let field = SettingsWindow.searchField(in: root) {
            _ = makeFirstResponder(field)
            field.selectText(nil)
            return true
        }
        return settingsNavigation != nil
    }

    override func sendEvent(_ event: NSEvent) {
        let isMouseDown = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
        if isMouseDown {
            if NSApp.activationPolicy() == .regular, !TerminalView.appIsActive() {
                NSApp.activate(ignoringOtherApps: true)
            }
            if !isKeyWindow, isVisible {
                makeKeyAndOrderFront(nil)
            }
        }
        super.sendEvent(event)
    }

    /// ⌘W and ⌘F are decided below, after recorded shortcuts.
    override var handlesWindowKeyEquivalents: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if workspaceModel?.onRecordedShortcut?(event) == true { return true }
        if workspaceModel?.shortcutController?.bypassesDefaultNavigation(event) != true,
            event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
        {
            if event.charactersIgnoringModifiers?.lowercased() == "w" {
                performClose(nil)
                return true
            }
            if event.charactersIgnoringModifiers?.lowercased() == "f" {
                if focusSearchField() { return true }
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class SettingsSessionBox: ObservableObject {
    @Published var model: WorkspaceModel
    init(model: WorkspaceModel) { self.model = model }
}

private struct SettingsSidebarHost: View {
    @ObservedObject var sessionBox: SettingsSessionBox
    @ObservedObject var navigation: SettingsNavigation
    var body: some View {
        WorkspaceSettingsSidebar(model: sessionBox.model, navigation: navigation)
    }
}

private struct SettingsDetailHost: View {
    @ObservedObject var sessionBox: SettingsSessionBox
    @ObservedObject var navigation: SettingsNavigation
    var body: some View {
        WorkspaceSettingsView(model: sessionBox.model, navigation: navigation)
    }
}

struct WorkspaceSettingsPresenter: NSViewRepresentable {
    let chromeState: WorkspaceWindowChromeState
    @ObservedObject var model: WorkspaceModel
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(chromeState: chromeState, model: model)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.close(restoringFocus: false) }

    final class Coordinator: NSObject, NSWindowDelegate, NSToolbarDelegate {
        private var window: WorkspaceSettingsWindow?
        private var controller: NSSplitViewController?
        private var sessionBox: SettingsSessionBox?
        private let navigation = SettingsNavigation()
        private var navigationObservation: AnyCancellable?
        private let navigationButtons = NSSegmentedControl()
        private let pageTitle = NSTextField(labelWithString: "")
        private let navigationID = SettingsWindowChrome.navigationItem
        private let pageID = SettingsWindowChrome.pageTitleItem
        private let shortcutsID = NSToolbarItem.Identifier("fugue-shortcuts-configuration")
        private weak var chromeState: WorkspaceWindowChromeState?
        private weak var model: WorkspaceModel?
        private var applyScheduled = false
        private var activeModel: WorkspaceModel? { chromeState?.activeSession ?? model }

        func update(chromeState: WorkspaceWindowChromeState? = nil, model: WorkspaceModel) {
            if let chromeState { self.chromeState = chromeState }
            let current = chromeState?.activeSession ?? model
            self.model = current
            guard current.showSettings || model.showSettings || window != nil else { return }
            guard !applyScheduled else { return }
            applyScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.applyScheduled = false
                guard let current = self.activeModel else { return }
                self.apply(model: current)
            }
        }
        private func apply(model: WorkspaceModel) {
            self.model = model
            guard model.showSettings, !model.isClosed else {
                close(restoringFocus: true)
                return
            }
            var requestedNavigation = false
            if let requested = model.pendingSettingsPage {
                let target = model.pendingSettingsTarget
                model.pendingSettingsPage = nil
                model.pendingSettingsTarget = nil
                if target == SettingsNavigation.agentCommandsTarget {
                    navigation.openAgentCommands()
                } else if let target {
                    navigation.select(requested, target: target)
                } else {
                    navigation.open(requested)
                }
                requestedNavigation = true
            }
            if let state = model.pendingSettingsActivity {
                model.pendingSettingsActivity = nil
                navigation.openActivity(state)
                requestedNavigation = true
            }
            navigation.shortcutActions = model.shortcutController?.actions.map { ($0.id, $0.title) } ?? []
            if let window {
                if window.workspaceModel !== model {
                    window.workspaceModel = model
                }
                if let sessionBox, sessionBox.model !== model {
                    sessionBox.model = model
                }
                let appearance: NSAppearance.Name = model.dark ? .darkAqua : .aqua
                if window.appearance?.name != appearance { window.appearance = NSAppearance(named: appearance) }
                let shouldActivate = model.pendingSettingsActivate
                model.pendingSettingsActivate = false
                model.settingsPresentationPending = false
                if (requestedNavigation || shouldActivate), NSApp.activationPolicy() != .prohibited {
                    ShortcutToolTipController.shared.dismiss()
                    if shouldActivate { NSApp.activate(ignoringOtherApps: true) }
                    window.makeKeyAndOrderFront(nil)
                }
                return
            }
            let window = SettingsWindowChrome.makeWindow(WorkspaceSettingsWindow.self)
            window.workspaceModel = model
            window.settingsNavigation = navigation
            window.title = L("Settings") + " - " + L(navigation.title)
            let sessionBox = SettingsSessionBox(model: model)
            self.sessionBox = sessionBox
            let split = SettingsWindowChrome.makeSplit(
                sidebar: SettingsWindowChrome.hosting(SettingsSidebarHost(sessionBox: sessionBox, navigation: navigation)),
                detail: SettingsWindowChrome.hosting(SettingsDetailHost(sessionBox: sessionBox, navigation: navigation)))
            window.contentViewController = split
            window.delegate = self
            window.appearance = NSAppearance(named: model.dark ? .darkAqua : .aqua)
            self.window = window
            controller = split
            window.toolbar = SettingsWindowChrome.makeToolbar(identifier: "fugue-settings-toolbar", delegate: self)
            SettingsWindowChrome.place(window, split: split)
            navigationObservation = Publishers.CombineLatest3(
                navigation.$route, navigation.$query,
                NotificationCenter.default.publisher(for: Localization.didChange).map { _ in () }.prepend(())
            )
            .sink { [weak self] route, query, _ in self?.refreshToolbar(route: route, query: query) }
            ShortcutToolTipController.shared.dismiss()
            SettingsWindowChrome.center(window, on: model.window?.screen)
            let shouldActivate = model.pendingSettingsActivate
            model.pendingSettingsActivate = false
            if NSApp.activationPolicy() != .prohibited {
                if shouldActivate { NSApp.activate(ignoringOtherApps: true) }
                window.makeKeyAndOrderFront(nil)
            }
            model.settingsPresentationPending = false
        }
        func close(restoringFocus: Bool) {
            guard let window else { return }
            let restore = restoringFocus && window.isKeyWindow && NSApp.isActive
            self.window = nil
            controller = nil
            sessionBox = nil
            navigationObservation = nil
            window.delegate = nil
            window.close()
            if restore, let model = activeModel, !model.isClosed {
                model.window?.makeKeyAndOrderFront(nil)
                model.restoreTerminalFocus()
            }
        }
        func windowWillClose(_ notification: Notification) {
            guard notification.object as? NSWindow === window else { return }
            let restore = window?.isKeyWindow == true && NSApp.isActive
            window = nil
            controller = nil
            sessionBox = nil
            navigationObservation = nil
            DispatchQueue.main.async { [weak self] in
                guard let model = self?.activeModel, !model.isClosed else { return }
                model.showSettings = false
                if restore {
                    model.window?.makeKeyAndOrderFront(nil)
                    model.restoreTerminalFocus()
                }
            }
        }
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.sidebarTrackingSeparator, navigationID, pageID, .flexibleSpace]
        }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar) + [shortcutsID]
        }
        func toolbar(
            _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            let item = NSToolbarItem(itemIdentifier: identifier)
            if identifier == navigationID {
                SettingsWindowChrome.configureNavigationButtons(
                    navigationButtons, target: self, action: #selector(navigateToolbar(_:)))
                item.view = navigationButtons
            } else if identifier == pageID {
                SettingsWindowChrome.configurePageTitle(pageTitle, title: navigation.title)
                item.view = pageTitle
            } else if identifier == shortcutsID, let activeModel, let shortcuts = activeModel.shortcutController {
                let view = NSHostingView(
                    rootView: ShortcutConfigurationToolbar(
                        controller: shortcuts,
                        isValid: { [weak self] in
                            guard let active = self?.activeModel else { return false }
                            return !active.isClosed && active.showSettings
                        }))
                view.frame = NSRect(x: 0, y: 0, width: 36, height: 36)
                view.sizingOptions = []
                item.view = view
                item.label = "Configuration"
                item.toolTip = "Reset shortcuts recorded in the app"
            } else {
                return nil
            }
            return item
        }
        private func refreshToolbar(route: SettingsRoute, query: String) {
            let title = route.title
            window?.title = L("Settings") + " - " + L(title)
            SettingsWindowChrome.refresh(
                navigationButtons: navigationButtons, pageTitle: pageTitle, title: L(title),
                canGoBack: route.canGoBack, canGoForward: route.canGoForward, localize: .terminal)
            if let toolbar = window?.toolbar {
                let index = toolbar.items.firstIndex { $0.itemIdentifier == shortcutsID }
                if route.page == .shortcuts, !route.search, index == nil {
                    toolbar.insertItem(withItemIdentifier: shortcutsID, at: toolbar.items.count)
                } else if route.page != .shortcuts || route.search, let index {
                    toolbar.removeItem(at: index)
                }
            }
        }
        @objc private func navigateToolbar(_ sender: NSSegmentedControl) {
            if sender.selectedSegment == 0 {
                navigation.back()
            } else if sender.selectedSegment == 1 {
                navigation.forward()
            }
        }
        func windowDidBecomeKey(_ notification: Notification) { activeModel?.settingsDidBecomeKey() }
        func windowDidResignKey(_ notification: Notification) {
            if activeModel?.window?.isKeyWindow == true {
                activeModel?.clearSettingsInputBlock()
            }
        }
        deinit {
            window?.delegate = nil
            window?.close()
        }
    }
}
