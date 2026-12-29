import AppKit
import Foundation

enum WorkspaceTabBarButton: String, Codable, CaseIterable, Hashable {
    case activity
    case commandPalette
    case newTab

    var label: String {
        switch self {
        case .activity: return "Activity"
        case .commandPalette: return "Command Palette"
        case .newTab: return "New Tab"
        }
    }

    var symbol: String {
        switch self {
        case .activity: return "eye"
        case .commandPalette: return "command"
        case .newTab: return "plus"
        }
    }
}

enum WorkspacePaneHeaderButton: String, Codable, CaseIterable, Hashable {
    case splitRight
    case splitDown
    case floatPane
    case zoomPane
    case minimizeFloating
    case closePane

    var label: String {
        switch self {
        case .splitRight: return "Split Right"
        case .splitDown: return "Split Down"
        case .floatPane: return "Float Pane"
        case .zoomPane: return "Zoom Pane"
        case .minimizeFloating: return "Minimize Floating Window"
        case .closePane: return "Close Pane"
        }
    }

    var symbol: String {
        switch self {
        case .splitRight: return "rectangle.split.2x1"
        case .splitDown: return "rectangle.split.1x2"
        case .floatPane: return "rectangle.on.rectangle"
        case .zoomPane: return "arrow.up.left.and.arrow.down.right"
        case .minimizeFloating: return "menubar.dock.rectangle"
        case .closePane: return "xmark"
        }
    }
}

struct ChromeButtonPreferences: Codable, Equatable {
    var format = "fugue-chrome-buttons-v1"
    var hiddenTabButtons: Set<WorkspaceTabBarButton> = []
    var hiddenPaneButtons: Set<WorkspacePaneHeaderButton> = []

    init(
        hiddenTabButtons: Set<WorkspaceTabBarButton> = [],
        hiddenPaneButtons: Set<WorkspacePaneHeaderButton> = []
    ) {
        self.hiddenTabButtons = hiddenTabButtons
        self.hiddenPaneButtons = hiddenPaneButtons
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case hiddenTabButtons
        case hiddenPaneButtons
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        format = try values.decode(String.self, forKey: .format)
        let rawTabs = try values.decodeIfPresent([String].self, forKey: .hiddenTabButtons) ?? []
        hiddenTabButtons = Set(rawTabs.compactMap(WorkspaceTabBarButton.init(rawValue:)))
        let rawPanes = try values.decodeIfPresent([String].self, forKey: .hiddenPaneButtons) ?? []
        hiddenPaneButtons = Set(rawPanes.compactMap(WorkspacePaneHeaderButton.init(rawValue:)))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(format, forKey: .format)
        try container.encode(hiddenTabButtons.map(\.rawValue).sorted(), forKey: .hiddenTabButtons)
        try container.encode(hiddenPaneButtons.map(\.rawValue).sorted(), forKey: .hiddenPaneButtons)
    }

    static let standard = Self()
    static let didChange = Notification.Name("FugueChromeButtonPreferencesChanged")

    static func load(_ defaults: UserDefaults) -> Self {
        guard let bytes = defaults.data(forKey: "chromeButtonPreferences"),
              let value = try? JSONDecoder().decode(Self.self, from: bytes),
              value.format == standard.format else { return standard }
        return value
    }
}

/// Tab menu items that bind the tab to a Feishu group in flat chat mode, or release it.
private func addFeishuGroupBindingItems(to menu: NSMenu, model: WorkspaceModel, paneID: UUID, enabled: Bool) {
    MainActor.assumeIsolated {
        let bridge = model.resolvedFeishuBridge
        guard bridge.offersGroupBinding, model.panes[paneID]?.isClosed == false else { return }
        bridge.refreshDiscoveredChats()
        let bound = bridge.groupBinding(forPane: paneID)
        let bindItem = NSMenuItem(title: L("Bind to Feishu Group"), action: nil, keyEquivalent: "")
        bindItem.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
        let groups = NSMenu(title: bindItem.title)
        groups.autoenablesItems = false
        groups.addItem(ClosureMenuItem(title: L("New Group"), symbol: "plus.bubble", enabled: enabled) { [weak bridge] in
            Task { @MainActor in await bridge?.createGroupAndBindFromTabMenu(paneID: paneID) }
        })
        let chats = bridge.discoveredChats
        if !chats.isEmpty { groups.addItem(.separator()) }
        for chat in chats {
            groups.addItem(ClosureMenuItem(
                title: chat.name.isEmpty ? chat.id : chat.name,
                state: bound?.chatID == chat.id ? .on : .off,
                enabled: enabled && bound?.chatID != chat.id
            ) { [weak bridge] in
                Task { @MainActor in await bridge?.bindGroupFromTabMenu(chatID: chat.id, chatName: chat.name, paneID: paneID) }
            })
        }
        bindItem.submenu = groups
        bindItem.isEnabled = enabled
        menu.addItem(bindItem)
        if let bound {
            menu.addItem(ClosureMenuItem(title: L("Unbind from Feishu Group"), symbol: "pin.slash", enabled: enabled) { [weak bridge] in
                Task { @MainActor in await bridge?.unbindGroupFromTabMenu(chatID: bound.chatID) }
            })
        }
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(
        title: String,
        symbol: String? = nil,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        state: NSControl.StateValue = .off,
        enabled: Bool = true,
        handler: @escaping () -> Void
    ) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke(_:)), keyEquivalent: keyEquivalent)
        self.keyEquivalentModifierMask = modifiers
        self.target = self
        self.state = state
        self.isEnabled = enabled
        if let symbol {
            self.image = FugueCustomSymbols.nsImage(named: symbol)
        }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is unsupported")
    }

    @objc private func invoke(_ sender: Any?) {
        guard isEnabled else { return }
        handler()
    }
}

enum WorkspaceContextMenuBuilder {
    static func openThemesSettings(for model: WorkspaceModel) {
        guard !model.isClosed, !model.settingsBlocksInput, model.error == nil,
              model.window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        if let existing = NSApp?.windows.compactMap({ $0 as? WorkspaceSettingsWindow })
            .first(where: { $0.isVisible && $0.workspaceModel === model }) {
            existing.settingsNavigation?.select(.themes)
            existing.makeKeyAndOrderFront(nil)
        } else {
            model.pendingSettingsPage = .themes
            model.showSettings = true
        }
    }

    static func makeCustomizeViewMenu(model: WorkspaceModel) -> NSMenu {
        let menu = NSMenu(title: L("Customize View"))
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil

        menu.addItem(ClosureMenuItem(title: L("Change Theme…"), enabled: admitted) { [weak model] in
            guard let model else { return }
            openThemesSettings(for: model)
        })
        menu.addItem(.separator())

        let schemes = NSMenu(title: L("Color Scheme"))
        schemes.autoenablesItems = false
        schemes.addItem(ClosureMenuItem(
            title: L("Auto"),
            state: model.colorScheme == .auto ? .on : .off,
            enabled: admitted
        ) { [weak model] in
            guard let model, !model.isClosed else { return }
            model.colorScheme = .auto
        })
        schemes.addItem(.separator())
        schemes.addItem(ClosureMenuItem(
            title: L("Light"),
            state: model.colorScheme == .light ? .on : .off,
            enabled: admitted
        ) { [weak model] in
            guard let model, !model.isClosed else { return }
            model.colorScheme = .light
        })
        schemes.addItem(ClosureMenuItem(
            title: L("Dark"),
            state: model.colorScheme == .dark ? .on : .off,
            enabled: admitted
        ) { [weak model] in
            guard let model, !model.isClosed else { return }
            model.colorScheme = .dark
        })
        let schemesItem = NSMenuItem(title: L("Color Scheme"), action: nil, keyEquivalent: "")
        schemesItem.submenu = schemes
        menu.addItem(schemesItem)

        let tabStyles = NSMenu(title: L("Tab Style"))
        tabStyles.autoenablesItems = false
        let tabStyleSymbols: [WorkspaceTabStyle: String] = [
            .above: "menubar.rectangle",
            .left: "sidebar.leading",
            .right: "sidebar.trailing"
        ]
        for style in WorkspaceTabStyle.allCases {
            tabStyles.addItem(ClosureMenuItem(
                title: L(style.label),
                symbol: tabStyleSymbols[style],
                state: model.tabStyle == style ? .on : .off,
                enabled: admitted
            ) { [weak model] in
                guard let model, !model.isClosed else { return }
                model.tabStyle = style
            })
        }
        let tabStylesItem = NSMenuItem(title: L("Tab Style"), action: nil, keyEquivalent: "")
        tabStylesItem.submenu = tabStyles
        menu.addItem(tabStylesItem)

        let paneStyles = NSMenu(title: L("Pane Style"))
        paneStyles.autoenablesItems = false
        let paneStyleSymbols: [WorkspacePaneStyle: String] = [
            .comfortable: "rectangle.grid.2x2",
            .compact: "rectangle.split.2x2"
        ]
        for style in WorkspacePaneStyle.allCases {
            paneStyles.addItem(ClosureMenuItem(
                title: L(style.label),
                symbol: paneStyleSymbols[style],
                state: model.paneStyle == style ? .on : .off,
                enabled: admitted
            ) { [weak model] in
                guard let model, !model.isClosed else { return }
                model.paneStyle = style
            })
        }
        let paneStylesItem = NSMenuItem(title: L("Pane Style"), action: nil, keyEquivalent: "")
        paneStylesItem.submenu = paneStyles
        menu.addItem(paneStylesItem)

        let interfaceStyles = NSMenu(title: L("Interface Style"))
        interfaceStyles.autoenablesItems = false
        for style in WorkspaceInterfaceAppearance.Style.allCases {
            interfaceStyles.addItem(ClosureMenuItem(
                title: L(style.label),
                state: model.interfaceAppearance.style == style ? .on : .off,
                enabled: admitted
            ) { [weak model] in
                guard let model, !model.isClosed else { return }
                model.interfaceAppearance.style = style
            })
        }
        interfaceStyles.addItem(.separator())
        interfaceStyles.addItem(ClosureMenuItem(
            title: L("Tint with Theme"),
            state: model.interfaceAppearance.tintWithTheme ? .on : .off,
            enabled: admitted
        ) { [weak model] in
            guard let model, !model.isClosed else { return }
            model.interfaceAppearance.tintWithTheme.toggle()
        })
        let interfaceStylesItem = NSMenuItem(title: L("Interface Style"), action: nil, keyEquivalent: "")
        interfaceStylesItem.submenu = interfaceStyles
        menu.addItem(interfaceStylesItem)

        menu.addItem(.separator())

        let tabButtons = NSMenu(title: L("Tab Buttons"))
        tabButtons.autoenablesItems = false
        for button in WorkspaceTabBarButton.allCases {
            tabButtons.addItem(ClosureMenuItem(
                title: L(button.label),
                symbol: button.symbol,
                state: model.isTabButtonVisible(button) ? .on : .off,
                enabled: admitted
            ) { [weak model] in
                guard let model, !model.isClosed else { return }
                model.toggleTabButton(button)
            })
        }
        let tabButtonsItem = NSMenuItem(title: L("Tab Buttons"), action: nil, keyEquivalent: "")
        tabButtonsItem.submenu = tabButtons
        menu.addItem(tabButtonsItem)

        let paneButtons = NSMenu(title: L("Pane Buttons"))
        paneButtons.autoenablesItems = false
        for button in WorkspacePaneHeaderButton.allCases {
            paneButtons.addItem(ClosureMenuItem(
                title: L(button.label),
                symbol: button.symbol,
                state: model.isPaneButtonVisible(button) ? .on : .off,
                enabled: admitted && model.showsPaneHeaders
            ) { [weak model] in
                guard let model, !model.isClosed else { return }
                model.togglePaneButton(button)
            })
        }
        let paneButtonsItem = NSMenuItem(title: L("Pane Buttons"), action: nil, keyEquivalent: "")
        paneButtonsItem.submenu = paneButtons
        menu.addItem(paneButtonsItem)

        return menu
    }

    private static func resolvedShortcut(
        actionID: String,
        model: WorkspaceModel,
        defaultKey: String = "",
        defaultModifiers: NSEvent.ModifierFlags = []
    ) -> (key: String, modifiers: NSEvent.ModifierFlags) {
        if let controller = model.shortcutController,
           controller.actions.contains(where: { $0.id == actionID }) {
            let seq = controller.sequence(for: actionID)
            if seq.count == 1, let stroke = seq.first, !stroke.key.hasPrefix("code:") {
                return (stroke.logicalKey, stroke.nativeFlags)
            }
            if seq.isEmpty {
                return ("", [])
            }
        }
        return (defaultKey, defaultModifiers)
    }

    static func makeBackgroundMenu(model: WorkspaceModel, style: WorkspaceTabStyle? = nil) -> NSMenu {
        let resolvedStyle = style ?? model.tabStyle
        if resolvedStyle.isSidebar {
            return makeSidebarBackgroundMenu(model: model)
        }
        return makeHorizontalTabBarBackgroundMenu(model: model)
    }

    static func makeSidebarBackgroundMenu(model: WorkspaceModel) -> NSMenu {
        let menu = NSMenu(title: L("Session"))
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil

        let newTabShortcut = resolvedShortcut(actionID: "newTab", model: model, defaultKey: "t", defaultModifiers: .command)
        menu.addItem(ClosureMenuItem(
            title: L("New Tab"),
            symbol: "plus",
            keyEquivalent: newTabShortcut.key,
            modifiers: newTabShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            model?.newTab()
        })
        menu.addItem(.separator())

        let renameShortcut = resolvedShortcut(actionID: "renameWorkspace", model: model)
        menu.addItem(ClosureMenuItem(
            title: L("Rename Session…"),
            keyEquivalent: renameShortcut.key,
            modifiers: renameShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            model?.renameWorkspace()
        })

        let closeSessionShortcut = resolvedShortcut(actionID: "closeSession", model: model)
        menu.addItem(ClosureMenuItem(
            title: L("Close Session"),
            keyEquivalent: closeSessionShortcut.key,
            modifiers: closeSessionShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            guard let model else { return }
            model.requestCloseSession(model.controlID)
        })
        menu.addItem(.separator())

        let newSessionShortcut = resolvedShortcut(actionID: "newSession", model: model)
        menu.addItem(ClosureMenuItem(
            title: L("New Session"),
            symbol: "rectangle.stack.badge.plus",
            keyEquivalent: newSessionShortcut.key,
            modifiers: newSessionShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            Task { @MainActor in
                model?.createSessionOnCurrentHost()
            }
        })
        let savedHosts: [(id: UUID, name: String, online: Bool)] = MainActor.assumeIsolated {
            RemoteHostManager.shared.hosts.map { host in
                (host.id, host.displayName, RemoteHostManager.shared.state(for: host.id).isConnected)
            }
        }
        if !savedHosts.isEmpty {
            let hostSubmenuItem = NSMenuItem(title: L("New Session on Host"), action: nil, keyEquivalent: "")
            if let img = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) {
                img.isTemplate = true
                hostSubmenuItem.image = img
            }
            let hostMenu = NSMenu(title: L("New Session on Host"))
            hostMenu.autoenablesItems = false
            hostMenu.addItem(ClosureMenuItem(
                title: L("This Mac"),
                symbol: "laptopcomputer",
                enabled: admitted
            ) { [weak model] in
                _ = model?.createSession()
            })
            for host in savedHosts {
                let hostID = host.id
                hostMenu.addItem(ClosureMenuItem(
                    title: host.online ? host.name : "\(host.name) (\(L("Offline")))",
                    symbol: "globe",
                    enabled: admitted
                ) {
                    Task { @MainActor in
                        RemoteHostManager.shared.createSessionOrReconnect(on: hostID)
                    }
                })
            }
            hostSubmenuItem.submenu = hostMenu
            menu.addItem(hostSubmenuItem)
        }
        menu.addItem(ClosureMenuItem(
            title: L("Add Remote Host…"),
            symbol: FugueCustomSymbols.globeBadgePlus,
            enabled: admitted
        ) { [weak model] in
            model?.presentAddRemoteHost()
        })
        menu.addItem(.separator())

        let customizeItem = NSMenuItem(title: L("Customize View"), action: nil, keyEquivalent: "")
        customizeItem.submenu = makeCustomizeViewMenu(model: model)
        menu.addItem(customizeItem)

        return menu
    }

    static func makeHorizontalTabBarBackgroundMenu(model: WorkspaceModel) -> NSMenu {
        let menu = NSMenu(title: L("Tab Bar"))
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil

        let newTabShortcut = resolvedShortcut(actionID: "newTab", model: model, defaultKey: "t", defaultModifiers: .command)
        menu.addItem(ClosureMenuItem(
            title: L("New Tab"),
            symbol: "plus",
            keyEquivalent: newTabShortcut.key,
            modifiers: newTabShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            model?.newTab()
        })

        let newSessionShortcut = resolvedShortcut(actionID: "newSession", model: model)
        menu.addItem(ClosureMenuItem(
            title: L("New Session"),
            symbol: "rectangle.stack.badge.plus",
            keyEquivalent: newSessionShortcut.key,
            modifiers: newSessionShortcut.modifiers,
            enabled: admitted
        ) { [weak model] in
            _ = model?.createSession()
        })
        menu.addItem(.separator())

        let customizeItem = NSMenuItem(title: L("Customize View"), action: nil, keyEquivalent: "")
        customizeItem.submenu = makeCustomizeViewMenu(model: model)
        menu.addItem(customizeItem)

        return menu
    }

    static func makeGroupHeaderMenu(model: WorkspaceModel, sessionID: UUID? = nil) -> NSMenu {
        let targetID = sessionID ?? model.controlID
        let targetSession = model.sessionStore.session(for: targetID) ?? model
        let menu = NSMenu(title: targetSession.workspaceName)
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !targetSession.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil
        let collapsed = model.isSessionCollapsed(targetID)
        let sessionCount = max(1, model.sessionStore.sessions.filter { !$0.isClosed }.count)

        menu.addItem(ClosureMenuItem(
            title: L("New Tab in Session"),
            enabled: admitted
        ) { [weak model] in
            model?.createTabInSession(targetID)
        })
        menu.addItem(.separator())

        menu.addItem(ClosureMenuItem(
            title: L("Rename Session…"),
            enabled: admitted
        ) { [weak model] in
            model?.beginInlineSessionRename(targetID)
        })
        _ = (collapsed, sessionCount)

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(
            title: L("Move Session Up"),
            symbol: "arrow.up.square",
            enabled: admitted && !model.isSidebarFiltering && model.sessionStore.canMoveSession(targetID, direction: -1)
        ) { [weak model] in
            model?.moveSession(targetID, direction: -1)
        })
        menu.addItem(ClosureMenuItem(
            title: L("Move Session Down"),
            symbol: "arrow.down.square",
            enabled: admitted && !model.isSidebarFiltering && model.sessionStore.canMoveSession(targetID, direction: 1)
        ) { [weak model] in
            model?.moveSession(targetID, direction: 1)
        })

        menu.addItem(.separator())
        if let hostID = targetSession.remoteHostID {
            let hostLabel = targetSession.remoteHostName ?? L("Remote Host")
            menu.addItem(ClosureMenuItem(
                title: "\(L("New Session on")) \(hostLabel)",
                symbol: "rectangle.stack.badge.plus",
                enabled: admitted
            ) {
                Task { @MainActor in
                    RemoteHostManager.shared.createSession(on: hostID)
                }
            })
            menu.addItem(ClosureMenuItem(
                title: L("Edit Host…"),
                symbol: "pencil",
                enabled: admitted
            ) {
                Task { @MainActor in
                    AddRemoteHostWindowController.shared.presentEdit(hostID: hostID, over: NSApp.keyWindow)
                }
            })
            menu.addItem(ClosureMenuItem(
                title: L("Disconnect Host"),
                symbol: "bolt.slash",
                enabled: admitted
            ) {
                Task { @MainActor in
                    RemoteHostManager.shared.disconnect(hostID: hostID)
                }
            })
            menu.addItem(ClosureMenuItem(
                title: L("Remove Host"),
                symbol: "trash",
                enabled: admitted
            ) {
                Task { @MainActor in
                    RemoteHostManager.shared.remove(hostID: hostID)
                }
            })
            menu.addItem(.separator())
        }
        let closeSessionShortcut = resolvedShortcut(actionID: "closeSession", model: model)
        menu.addItem(ClosureMenuItem(
            title: L("Close Session"),
            keyEquivalent: targetID == model.controlID ? closeSessionShortcut.key : "",
            modifiers: targetID == model.controlID ? closeSessionShortcut.modifiers : [],
            enabled: admitted
        ) { [weak model] in
            model?.requestCloseSession(targetID)
        })
        return menu
    }

    static func makeTabMenu(
        model: WorkspaceModel,
        tabID: UUID,
        style: WorkspaceTabStyle,
        paneID: UUID? = nil,
        sessionID: UUID? = nil
    ) -> NSMenu {
        let menu = NSMenu(title: L("Tab"))
        menu.autoenablesItems = false
        let owner = sessionID.flatMap { model.sessionStore.session(for: $0) }
            ?? model.sessionStore.sessions.first(where: { $0.tabs.contains(where: { $0.id == tabID }) })
            ?? model
        guard let tab = owner.tabs.first(where: { $0.id == tabID }) else { return menu }
        let admitted = !model.isClosed && !owner.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil

        let muted = owner.isTabMuted(tabID)
        menu.addItem(ClosureMenuItem(
            title: L("Rename Tab…"),
            enabled: admitted
        ) { [weak model, weak owner] in
            guard let model, let owner else { return }
            if owner !== model {
                model.selectTabInSession(sessionID: owner.controlID, tabID: tabID)
            }
            owner.renameTab(tabID)
        })
        menu.addItem(ClosureMenuItem(
            title: L(muted ? "Unmute Tab" : "Mute Tab"),
            symbol: muted ? "speaker.wave.2" : "speaker.slash",
            enabled: admitted
        ) { [weak owner] in
            owner?.toggleTabMuted(tabID)
        })
        let webShellEnabled = MainActor.assumeIsolated { model.resolvedFeishuBridge.preferences.webShellEnabled }
        if webShellEnabled {
            let targetPaneID = paneID ?? tab.focused
            menu.addItem(ClosureMenuItem(
                title: L("Copy Web Shell Link"),
                symbol: "link",
                enabled: admitted && owner.panes[targetPaneID]?.isClosed == false
            ) { [weak model] in
                guard let model else { return }
                let url = MainActor.assumeIsolated { model.resolvedFeishuBridge.permanentWebShellURL(for: targetPaneID) }
                guard let url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
            })
        }
        addFeishuGroupBindingItems(to: menu, model: model, paneID: paneID ?? tab.focused, enabled: admitted)
        menu.addItem(.separator())

        let canReorder = admitted && !(style.isSidebar && model.isSidebarFiltering)
        menu.addItem(ClosureMenuItem(
            title: L(style.isSidebar ? "Move Tab Up" : "Move Tab Left"),
            symbol: style.isSidebar ? "arrow.up.square" : "arrow.left.square",
            keyEquivalent: owner === model ? String(UnicodeScalar(NSPageUpFunctionKey)!) : "",
            modifiers: owner === model ? [.control, .shift] : [],
            enabled: canReorder && owner.canMoveTab(-1, tab: tabID)
        ) { [weak owner] in
            owner?.moveTab(-1, tab: tabID)
        })
        menu.addItem(ClosureMenuItem(
            title: L(style.isSidebar ? "Move Tab Down" : "Move Tab Right"),
            symbol: style.isSidebar ? "arrow.down.square" : "arrow.right.square",
            keyEquivalent: owner === model ? String(UnicodeScalar(NSPageDownFunctionKey)!) : "",
            modifiers: owner === model ? [.control, .shift] : [],
            enabled: canReorder && owner.canMoveTab(1, tab: tabID)
        ) { [weak owner] in
            owner?.moveTab(1, tab: tabID)
        })
        // Where the tab can go besides its own strip: another session, here or in another window,
        // a new session, or a window of its own.
        let moveTo = NSMenuItem(title: L("Move Tab to"), action: nil, keyEquivalent: "")
        let destinations = NSMenu(title: moveTo.title)
        destinations.autoenablesItems = false
        let targets = owner.tabMoveDestinations
        let followsTab = owner === model && model.selectedTab == tabID
        for session in targets.here {
            destinations.addItem(ClosureMenuItem(title: session.workspaceName, enabled: admitted) { [weak model, weak owner, weak session] in
                guard let owner, let session, owner.moveTab(tabID, to: session) else { return }
                if followsTab { model?.selectSession(session.controlID) }
            })
        }
        if !targets.here.isEmpty && !targets.elsewhere.isEmpty { destinations.addItem(.separator()) }
        for session in targets.elsewhere {
            destinations.addItem(ClosureMenuItem(title: session.workspaceName, symbol: "macwindow", enabled: admitted) { [weak owner, weak session] in
                guard let owner, let session else { return }
                owner.moveTab(tabID, to: session)
            })
        }
        if !targets.here.isEmpty || !targets.elsewhere.isEmpty { destinations.addItem(.separator()) }
        destinations.addItem(ClosureMenuItem(title: L("New Session"), symbol: "rectangle.stack.badge.plus", enabled: admitted && owner.tabs.count > 1) { [weak owner] in
            owner?.moveTabToNewSession(tabID)
        })
        destinations.addItem(ClosureMenuItem(title: L("New Window"), symbol: "macwindow.badge.plus", enabled: admitted && owner.canPresentTab(tabID)) { [weak owner] in
            owner?.presentTab(tabID)
        })
        moveTo.submenu = destinations
        moveTo.isEnabled = admitted
        menu.addItem(moveTo)
        menu.addItem(.separator())

        if tab.paneIDs.count > 1 {
            let targetPane = paneID.flatMap { tab.paneIDs.contains($0) ? $0 : nil } ?? tab.focused
            let showsClosePaneShortcut = owner === model && owner.selectedTab == tabID && targetPane == tab.focused
            menu.addItem(ClosureMenuItem(
                title: L("Close Pane"),
                symbol: "xmark",
                keyEquivalent: showsClosePaneShortcut ? "w" : "",
                modifiers: showsClosePaneShortcut ? .command : [],
                enabled: admitted && owner.panes[targetPane] != nil
            ) { [weak model] in
                model?.requestClosePane(targetPane, inTab: tabID)
            })
        }
        menu.addItem(ClosureMenuItem(
            title: L("Close Tab"),
            keyEquivalent: owner === model ? "w" : "",
            modifiers: owner === model ? [.command, .option] : [],
            enabled: admitted
        ) { [weak model] in
            model?.requestCloseTab(tabID)
        })

        return menu
    }

    /// Build 1758: right-clicking a tab bar button lists each button's visibility.
    /// Baseline: holding the toolbar New Tab button offers New Tab and New Session
    /// (its Add Remote Host… item is remote and left out).
    static func makeNewTabHoldMenu(model: WorkspaceModel) -> NSMenu {
        let menu = NSMenu(title: L("New Tab"))
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil
        menu.addItem(ClosureMenuItem(title: L("New Tab"), symbol: "plus", enabled: admitted) { [weak model] in model?.newTab() })
        menu.addItem(ClosureMenuItem(title: L("New Session"), symbol: "rectangle.stack.badge.plus", enabled: admitted) { [weak model] in
            _ = model?.createSession()
        })
        return menu
    }

    static func makeChromeButtonMenu(model: WorkspaceModel, button: WorkspaceTabBarButton) -> NSMenu {
        let menu = NSMenu(title: L(button.label))
        menu.autoenablesItems = false
        let admitted = !model.isClosed && !model.settingsBlocksInput && model.error == nil &&
            model.window?.attachedSheet == nil && NSApp.modalWindow == nil
        for candidate in WorkspaceTabBarButton.allCases {
            menu.addItem(ClosureMenuItem(
                title: L(candidate.label),
                symbol: candidate.symbol,
                state: model.isTabButtonVisible(candidate) ? .on : .off,
                enabled: admitted
            ) { [weak model] in
                model?.toggleTabButton(candidate)
            })
        }
        return menu
    }

    /// Build 1758 shows the sidebar background menu for the sidebar's own chrome buttons.
    static func makeSidebarToggleMenu(model: WorkspaceModel) -> NSMenu {
        makeSidebarBackgroundMenu(model: model)
    }
}
