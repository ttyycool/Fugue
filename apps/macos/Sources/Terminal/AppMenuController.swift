import AppKit
import Foundation
import FugueConfigurationValue
import FugueFoundation
import FugueControlProtocol

/// Owns Fugue's main menu construction, localization, shortcut controller installation,
/// and menu-item validation, keeping `AppDelegate` focused on application lifecycle.
final class AppMenuController {
    private weak var delegate: AppDelegate?
    private weak var checkForUpdatesMenuItem: NSMenuItem?
    private weak var updateServerMenuItem: NSMenuItem?
    private weak var relaunchUpdatedMenuItem: NSMenuItem?
    private var languageObserver: NSObjectProtocol?

    /// Weak keys: a freed item's address can be reused by a new one.
    private static let menuSources = NSMapTable<AnyObject, NSString>.weakToStrongObjects()

    init(delegate: AppDelegate) {
        self.delegate = delegate
    }

    deinit {
        if let languageObserver {
            NotificationCenter.default.removeObserver(languageObserver)
        }
    }

    /// Menu titles are written in English; the built menu is translated in place, so the
    /// item identities and key equivalents stay the same in every language.
    static func localize(_ menu: NSMenu) {
        func source(_ object: AnyObject, _ title: String) -> String {
            if let known = menuSources.object(forKey: object) { return known as String }
            menuSources.setObject(title as NSString, forKey: object)
            return title
        }
        menu.title = L(source(menu, menu.title))
        for item in menu.items where !item.isSeparatorItem {
            if item.action == #selector(AppDelegate.checkForUpdates(_:)) {
                item.title = L(MainActor.assumeIsolated { FugueAppUpdater.shared.phase.menuItemTitle })
            } else if !item.title.isEmpty {
                item.title = L(source(item, item.title))
            }
            if let submenu = item.submenu { localize(submenu) }
        }
    }

    func refreshUpdateMenuItemTitle() {
        checkForUpdatesMenuItem?.title = L(MainActor.assumeIsolated { FugueAppUpdater.shared.phase.menuItemTitle })
    }

    /// Update Fugue Server… and Relaunch Updated Fugue are in the app menu only while the install
    /// waits for them (`InstallCatchUpController`), also after their notice was dismissed.
    func refreshInstallCatchUpItems() {
        let (server, relaunch) = MainActor.assumeIsolated {
            (InstallCatchUpController.shared.offersServerUpdate, InstallCatchUpController.shared.offersRelaunch)
        }
        updateServerMenuItem?.isHidden = !server
        relaunchUpdatedMenuItem?.isHidden = !relaunch
    }

    // MARK: - Menu Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let delegate else { return false }
        if let result = validateApplicationItem(menuItem, delegate: delegate) { return result }
        if let result = validateAppearanceItem(menuItem, delegate: delegate) { return result }
        if let result = validateSessionItem(menuItem, delegate: delegate) { return result }
        if let result = validatePaneAndTabItem(menuItem, delegate: delegate) { return result }
        return delegate.active != nil
    }

    private func validateApplicationItem(_ menuItem: NSMenuItem, delegate: AppDelegate) -> Bool? {
        switch menuItem.action {
        case #selector(AppDelegate.copyConfigurationPath(_:)):
            return delegate.shortcutController?.configurationURL != nil && !delegate.terminationPending
        case #selector(AppDelegate.reloadConfiguration(_:)):
            return delegate.shortcutController?.configurationURL != nil
                && delegate.shortcutController?.configurationLoading == false
                && !delegate.terminationPending
        case #selector(AppDelegate.aboutFugue(_:)),
             #selector(AppDelegate.copyVersionInfo(_:)),
             #selector(AppDelegate.copyDebugInfo(_:)),
             #selector(AppDelegate.newWindow(_:)),
             #selector(AppDelegate.newSession(_:)),
             #selector(AppDelegate.quitFugue(_:)),
             #selector(AppDelegate.toggleVisibility(_:)),
             #selector(AppDelegate.grantPermissions(_:)),
             #selector(AppDelegate.addRemoteHost(_:)), #selector(AppDelegate.newSessionOnHost(_:)), #selector(AppDelegate.manageRemoteHosts(_:)),
             #selector(AppDelegate.openServerSettings(_:)), #selector(AppDelegate.pairMobileDevice(_:)),
             #selector(AppDelegate.restartFugueServer(_:)), #selector(AppDelegate.startFugueServer(_:)),
             #selector(AppDelegate.stopFugueServer(_:)), #selector(AppDelegate.openFugueDeck(_:)),
             #selector(AppDelegate.diagnostics(_:)),
             #selector(AppDelegate.showFugueHelp(_:)):
            return !delegate.terminationPending
        case #selector(AppDelegate.checkForUpdates(_:)):
            menuItem.title = L(MainActor.assumeIsolated { FugueAppUpdater.shared.phase.menuItemTitle })
            return !delegate.terminationPending
        case #selector(AppDelegate.installUpdate(_:)):
            return !delegate.terminationPending && MainActor.assumeIsolated {
                FugueAppUpdater.shared.phase.isReadyToInstall || FugueAppUpdater.shared.phase.availableVersion != nil
            }
        case #selector(AppDelegate.relaunchUpdateWhenIdle(_:)):
            return !delegate.terminationPending && MainActor.assumeIsolated {
                FugueAppUpdater.shared.phase.isReadyToInstall
            }
        case #selector(AppDelegate.updateFugueServer(_:)):
            return !delegate.terminationPending && MainActor.assumeIsolated { InstallCatchUpController.shared.offersServerUpdate }
        case #selector(AppDelegate.relaunchUpdatedFugue(_:)):
            return !delegate.terminationPending && MainActor.assumeIsolated { InstallCatchUpController.shared.offersRelaunch }
        case #selector(AppDelegate.openOnboarding(_:)):
            return !delegate.terminationPending
        case #selector(AppDelegate.installAgents(_:)):
            return !delegate.terminationPending && delegate.agentIntegrations != nil
        case #selector(AppDelegate.settings(_:)), #selector(AppDelegate.changeTheme(_:)):
            if let window = delegate.windowContext().key as? WorkspaceSettingsWindow {
                return !delegate.terminationPending && window.workspaceModel?.isClosed == false
            }
            return delegate.active != nil
        case #selector(AppDelegate.importThemeFile(_:)):
            if let window = delegate.windowContext().key as? WorkspaceSettingsWindow {
                return !delegate.terminationPending
                    && window.workspaceModel?.isClosed == false
                    && window.workspaceModel?.themeImportLoading == false
            }
            return delegate.active.map { !$0.themeImportLoading } ?? false
        default:
            return nil
        }
    }

    private func validateAppearanceItem(_ menuItem: NSMenuItem, delegate: AppDelegate) -> Bool? {
        let model = delegate.active
        switch menuItem.action {
        case #selector(AppDelegate.chooseInterfaceStyle(_:)):
            guard let value = menuItem.representedObject as? String,
                  let style = WorkspaceInterfaceAppearance.Style(rawValue: value) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.interfaceAppearance.style == style ? .on : .off
            return model != nil
        case #selector(AppDelegate.toggleTintWithTheme(_:)):
            menuItem.state = model?.interfaceAppearance.tintWithTheme == true ? .on : .off
            return model != nil
        case #selector(AppDelegate.toggleTabButton(_:)):
            guard let raw = menuItem.representedObject as? String,
                  let button = WorkspaceTabBarButton(rawValue: raw) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.isTabButtonVisible(button) == true ? .on : .off
            return model != nil
        case #selector(AppDelegate.toggleShowPaneHeaders(_:)):
            menuItem.state = model?.showsPaneHeaders == true ? .on : .off
            return model != nil
        case #selector(AppDelegate.togglePaneButton(_:)):
            guard let raw = menuItem.representedObject as? String,
                  let button = WorkspacePaneHeaderButton(rawValue: raw) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.isPaneButtonVisible(button) == true ? .on : .off
            return model?.showsPaneHeaders == true
        case #selector(AppDelegate.chooseColorScheme(_:)):
            guard let value = menuItem.representedObject as? String,
                  let scheme = WorkspaceColorScheme(rawValue: value) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.colorScheme == scheme ? .on : .off
            return model != nil
        case #selector(AppDelegate.choosePaneStyle(_:)):
            guard let value = menuItem.representedObject as? String,
                  let style = WorkspacePaneStyle(rawValue: value) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.paneStyle == style ? .on : .off
            return model != nil
        case #selector(AppDelegate.chooseTabStyle(_:)):
            guard let value = menuItem.representedObject as? String,
                  let style = WorkspaceTabStyle(rawValue: value) else {
                menuItem.state = .off
                return false
            }
            menuItem.state = model?.tabStyle == style ? .on : .off
            return model != nil
        case #selector(AppDelegate.toggleSidebar(_:)),
             #selector(AppDelegate.focusTabFilter(_:)),
             #selector(AppDelegate.showActivityBySession(_:)),
             #selector(AppDelegate.showActivityByPriority(_:)):
            return model?.tabStyle.isSidebar == true
        case #selector(AppDelegate.toggleTabStyle(_:)):
            return model != nil
        default:
            return nil
        }
    }

    private func validateSessionItem(_ menuItem: NSMenuItem, delegate: AppDelegate) -> Bool? {
        let model = delegate.active
        switch menuItem.action {
        case #selector(AppDelegate.changeSession(_:)),
             #selector(AppDelegate.goToAnything(_:)),
             #selector(AppDelegate.closeSession(_:)):
            return model != nil
        case #selector(AppDelegate.nextSession(_:)),
             #selector(AppDelegate.previousSession(_:)):
            guard let model else { return false }
            return model.sessionStore.sessions.filter { !$0.isClosed }.count > 1
        case #selector(AppDelegate.collapseSession(_:)):
            guard let model else { return false }
            menuItem.title = L(model.isSessionCollapsed(model.controlID) ? "Expand Session" : "Collapse Session")
            return model.tabStyle.isSidebar && model.sidebarVisible && !model.isSidebarFiltering
        case #selector(AppDelegate.collapseOtherSessions(_:)):
            guard let model else { return false }
            return model.tabStyle.isSidebar
                && model.sidebarVisible
                && !model.isSidebarFiltering
                && model.sessionStore.hasOtherExpandedSessions(excluding: model.controlID)
        case #selector(AppDelegate.expandSession(_:)):
            return model.map { $0.isSessionCollapsed($0.controlID) && $0.tabStyle.isSidebar } ?? false
        default:
            return nil
        }
    }

    private func validatePaneAndTabItem(_ menuItem: NSMenuItem, delegate: AppDelegate) -> Bool? {
        let model = delegate.active
        switch menuItem.action {
        case #selector(AppDelegate.resizePaneFromShortcut(_:)):
            guard let value = menuItem.representedObject as? [String: Any],
                  let raw = value["direction"] as? String,
                  let direction = PaneDirection(rawValue: raw) else { return false }
            return model?.keyboardResizeTarget(direction) != nil
        case #selector(AppDelegate.splitColumns(_:)), #selector(AppDelegate.splitLeft(_:)):
            return model?.canSplit(.columns) == true
        case #selector(AppDelegate.splitRows(_:)), #selector(AppDelegate.splitUp(_:)):
            return model?.canSplit(.rows) == true
        case #selector(AppDelegate.splitBestFit(_:)):
            return model?.bestFitSplitDirection() != nil
        case #selector(AppDelegate.movePaneDirection(_:)):
            guard PaneDirection.allCases.indices.contains(menuItem.tag) else { return false }
            return model?.paneMovementTarget(PaneDirection.allCases[menuItem.tag]) != nil
        case #selector(AppDelegate.moveTabLeft(_:)):
            return model?.canMoveTab(-1) == true
        case #selector(AppDelegate.moveTabRight(_:)):
            return model?.canMoveTab(1) == true
        case #selector(AppDelegate.floatPane(_:)):
            menuItem.title = L(model?.focusedPane.flatMap { model?.floatingGroup(for: $0.id) } == nil ? "Float Pane" : "Dock Pane")
            return model?.canToggleFloating() == true
        case #selector(AppDelegate.minimizeFloating(_:)),
             #selector(AppDelegate.minimizeAllFloating(_:)):
            return model?.hasFloatingLayers == true
        case #selector(AppDelegate.jumpToPreviousPrompt(_:)),
             #selector(AppDelegate.jumpToNextPrompt(_:)),
             #selector(AppDelegate.copyPaneID(_:)),
             #selector(AppDelegate.clearTerminal(_:)),
             #selector(AppDelegate.resetTerminal(_:)),
             #selector(AppDelegate.scrollFocusedPageUp(_:)),
             #selector(AppDelegate.scrollFocusedPageDown(_:)),
             #selector(AppDelegate.renamePane(_:)),
             #selector(AppDelegate.relayToAgent(_:)),
             #selector(AppDelegate.copyFromPane(_:)),
             #selector(AppDelegate.pasteIntoPane(_:)),
             #selector(AppDelegate.selectAllInPane(_:)),
             #selector(AppDelegate.newFloatingPane(_:)):
            return model?.focusedPane != nil
        case #selector(AppDelegate.closeOtherTabs(_:)):
            return (model?.tabs.count ?? 0) > 1
        case #selector(AppDelegate.closeOtherPanes(_:)):
            guard let model, let tab = model.tabs.first(where: { $0.id == model.selectedTab }) else { return false }
            return tab.paneIDs.count > 1
        case #selector(AppDelegate.zoomPane(_:)):
            return model?.canZoom() == true
        case #selector(AppDelegate.insertPath(_:)), #selector(AppDelegate.goToDirectory(_:)):
            return model?.canInsertPath == true
        case #selector(AppDelegate.moveTabToWindow(_:)):
            return model?.canPresentTab == true
        default:
            return nil
        }
    }

    // MARK: - Menu Construction

    private func item(
        _ title: String,
        _ action: Selector,
        _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = delegate
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    private func hidden(_ item: NSMenuItem) -> NSMenuItem {
        item.isHidden = true
        item.allowsKeyEquivalentWhenHidden = true
        return item
    }

    private func submenu(_ title: String, in parent: NSMenu) -> NSMenu {
        let child = NSMenu(title: title)
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = child
        parent.addItem(holder)
        return child
    }

    func buildMenu() {
        guard let delegate else { return }
        let menu = WorkspaceMenu()
        menu.navigationKeyEquivalent = { [weak delegate] event in
            if delegate?.routeRecordedShortcut(event) == true { return true }
            return delegate?.active?.performNavigationKeyEquivalent(event) ?? false
        }

        buildAppMenu(in: menu)
        buildFileMenu(in: menu)
        let editMenu = buildEditMenu(in: menu)
        buildViewMenu(in: menu)
        let windowMenu = buildWindowMenu(in: menu)
        let helpMenu = buildHelpMenu(in: menu)

        NSApp.helpMenu = helpMenu
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
        refreshInstallCatchUpItems()

        // AppKit appends AutoFill, Start Dictation and Emoji & Symbols to the Edit menu; the
        // Emoji & Symbols uses Globe/fn-E, while the copy AppKit gives a hand-built menu uses ⌘Space.
        for delay in [0.0, 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak editMenu] in
                guard let palette = editMenu?.items.first(where: { $0.action == #selector(NSApplication.orderFrontCharacterPalette(_:)) }) else { return }
                if palette.keyEquivalent != "e" || palette.keyEquivalentModifierMask != [.function] {
                    palette.keyEquivalent = "e"
                    palette.keyEquivalentModifierMask = [.function]
                }
            }
        }

        installShortcutController(on: menu, delegate: delegate)

        // Translated last, after the shortcut controller has read the English titles.
        Self.localize(menu)
        if languageObserver == nil {
            languageObserver = NotificationCenter.default.addObserver(forName: Localization.didChange, object: nil, queue: .main) { _ in
                if let menu = NSApp.mainMenu { AppMenuController.localize(menu) }
            }
        }
    }

    /// The SF Symbol of Fugue › Settings….
    static let settingsSymbolName = "gearshape"

    /// macOS 26 shows icons beside menu items, and gives About Fugue and Check for Updates… theirs
    /// itself; Settings… (a title of our own wording) gets none, so it is given the gear macOS
    /// uses for Settings. Earlier macOS shows no icons in this menu, so none is added there.
    static func giveSettingsItemItsIcon(_ item: NSMenuItem) {
        guard #available(macOS 26.0, *) else { return }
        item.image = NSImage(systemSymbolName: settingsSymbolName, accessibilityDescription: nil)
    }

    private func buildAppMenu(in menu: NSMenu) {
        // Actions omitted
        // from the visible menus stay registered as hidden items so recorded shortcuts,
        // the palette, Lua and the CLI resolve the same identities.
        let app = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = app
        menu.addItem(appItem)

        app.addItem(item("About Fugue", #selector(AppDelegate.aboutFugue(_:))))
        let checkUpdates = item("Check for Updates...", #selector(AppDelegate.checkForUpdates(_:)))
        checkForUpdatesMenuItem = checkUpdates
        app.addItem(checkUpdates)
        // Shown only while they have something to do (`refreshInstallCatchUpItems`).
        let updateServer = item("Update Fugue Server…", #selector(AppDelegate.updateFugueServer(_:)))
        updateServer.isHidden = true
        updateServerMenuItem = updateServer
        app.addItem(updateServer)
        let relaunch = item("Relaunch Updated Fugue", #selector(AppDelegate.relaunchUpdatedFugue(_:)))
        relaunch.isHidden = true
        relaunchUpdatedMenuItem = relaunch
        app.addItem(relaunch)
        app.addItem(.separator())
        let settings = item("Settings…", #selector(AppDelegate.settings(_:)), ",")
        Self.giveSettingsItemItsIcon(settings)
        app.addItem(settings)
        app.addItem(hidden(item("Install Update", #selector(AppDelegate.installUpdate(_:)), "u", [.command, .shift])))
        app.addItem(hidden(item("Relaunch when Idle", #selector(AppDelegate.relaunchUpdateWhenIdle(_:)), "u", [.command, .shift, .option])))
        app.addItem(hidden(item("Dismiss Notice", #selector(AppDelegate.dismissNotice(_:)), ".", [.command, .shift])))
        app.addItem(hidden(item("Toggle Visibility", #selector(AppDelegate.toggleVisibility(_:)))))
        app.addItem(hidden(item("Open Onboarding Session…", #selector(AppDelegate.openOnboarding(_:)))))
        app.addItem(hidden(item("Grant System Permissions…", #selector(AppDelegate.grantPermissions(_:)))))
        app.addItem(hidden(item("Change Shortcut…", #selector(AppDelegate.changeShortcut(_:)))))
        app.addItem(hidden(item("Install Fugue for Agents", #selector(AppDelegate.installAgents(_:)))))
        app.addItem(.separator())

        let services = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        app.addItem(servicesItem)
        NSApp.servicesMenu = services
        app.addItem(.separator())

        app.addItem(NSMenuItem(title: "Hide Fugue", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(hideOthers)
        app.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        app.addItem(.separator())
        app.addItem(item("Quit Fugue", #selector(AppDelegate.quitFugue(_:)), "q"))
    }

    private func buildFileMenu(in menu: NSMenu) {
        let file = NSMenu(title: "File")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        menu.addItem(fileItem)

        file.addItem(item("New Window", #selector(AppDelegate.newWindow(_:)), "n"))
        file.addItem(item("New Session", #selector(AppDelegate.newSession(_:)), "n", [.command, .shift]))
        // Baseline: holding Option turns New Session into New Session on Host…
        let onHost = item("New Session on Host…", #selector(AppDelegate.newSessionOnHost(_:)), "n", [.command, .shift, .option])
        onHost.isAlternate = true
        file.addItem(onHost)
        file.addItem(item("Add Remote Host…", #selector(AppDelegate.addRemoteHost(_:))))
        file.addItem(item("New Tab", #selector(AppDelegate.newTab(_:)), "t"))
        file.addItem(item("Go to Directory…", #selector(AppDelegate.goToDirectory(_:)), "g", [.command, .shift]))
        file.addItem(.separator())
        file.addItem(hidden(item("Open Folder…", #selector(AppDelegate.openFolder(_:)))))
        file.addItem(hidden(item("Move Tab to New Window", #selector(AppDelegate.moveTabToWindow(_:)))))
        file.addItem(hidden(item("Rename Session…", #selector(AppDelegate.renameWorkspace(_:)))))
        file.addItem(hidden(item("Rename Tab…", #selector(AppDelegate.renameTab(_:)))))
        file.addItem(.separator())
        file.addItem(item("Close", #selector(AppDelegate.closePane(_:)), "w"))
        file.addItem(item("Close Tab", #selector(AppDelegate.closeTab(_:)), "w", [.command, .option]))
        file.addItem(item("Close Session", #selector(AppDelegate.closeSession(_:))))
        file.addItem(item("Close Window", #selector(AppDelegate.closeWindow(_:)), "w", [.command, .shift]))
    }

    private func buildEditMenu(in menu: NSMenu) -> NSMenu {
        let edit = NSMenu(title: "Edit")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        menu.addItem(editItem)

        edit.addItem(NSMenuItem(title: "Undo", action: NativeEditingSelectors.undo, keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: NativeEditingSelectors.redo, keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        edit.addItem(item("Insert Path…", #selector(AppDelegate.insertPath(_:)), "i", [.command, .control]))

        let findMenu = submenu("Find", in: edit)
        findMenu.addItem(item("Find…", #selector(AppDelegate.find(_:)), "f"))
        findMenu.addItem(.separator())
        findMenu.addItem(item("Find Next", #selector(AppDelegate.findOlder(_:)), "g"))
        let findPrevious = SharedKeyMenuItem(title: "Find Previous", action: #selector(AppDelegate.findNewer(_:)), keyEquivalent: "g")
        findPrevious.target = delegate
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        findPrevious.sharedKeyEquivalent = "g"
        findMenu.addItem(findPrevious)
        return edit
    }

    private func buildViewMenu(in menu: NSMenu) {
        let view = NSMenu(title: "View")
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewItem.submenu = view
        menu.addItem(viewItem)

        view.addItem(item("Command Palette…", #selector(AppDelegate.palette(_:)), "p", [.command, .shift]))
        view.addItem(item("Change Session…", #selector(AppDelegate.changeSession(_:)), "k"))
        // Build 1853 binds ⌘P to pane.go_to (Go to Anything); with the new quick switcher
        // experiment off it opens the session switcher, as Change Session does.
        view.addItem(hidden(item("Go to Anything", #selector(AppDelegate.goToAnything(_:)), "p")))
        view.addItem(item("Refresh Sessions", #selector(AppDelegate.refreshSessions(_:)), "r"))
        view.addItem(.separator())

        buildPaneSubmenu(in: view)
        view.addItem(.separator())
        buildCustomizeSubmenu(in: view)

        view.addItem(hidden(item("Import Theme File…", #selector(AppDelegate.importThemeFile(_:)))))
        view.addItem(hidden(item("Reload Config", #selector(AppDelegate.reloadConfiguration(_:)))))
        view.addItem(hidden(item("Copy Config File Path", #selector(AppDelegate.copyConfigurationPath(_:)))))
        view.addItem(hidden(item("Scroll Terminal to Top", #selector(AppDelegate.scrollTop(_:)))))
        view.addItem(hidden(item("Scroll Terminal to Bottom", #selector(AppDelegate.scrollBottom(_:)))))
        view.addItem(hidden(item("Toggle Tab Style", #selector(AppDelegate.toggleTabStyle(_:)), "s", [.command, .shift])))
        view.addItem(hidden(item("Show Activity by Session", #selector(AppDelegate.showActivityBySession(_:)))))
        view.addItem(hidden(item("Show Activity by Priority", #selector(AppDelegate.showActivityByPriority(_:)))))
        view.addItem(.separator())
        view.addItem(item("Reset Font Size", #selector(AppDelegate.resetFont(_:)), "0"))
        view.addItem(item("Increase Font Size", #selector(AppDelegate.largerFont(_:)), "+"))
        view.addItem(hidden(item("Increase Font Size", #selector(AppDelegate.largerFont(_:)), "=")))
        view.addItem(hidden(item("Increase Font Size", #selector(AppDelegate.largerFont(_:)), "+", [.command, .shift])))
        view.addItem(item("Decrease Font Size", #selector(AppDelegate.smallerFont(_:)), "-"))
        view.addItem(.separator())
        view.addItem(item("Toggle Sidebar", #selector(AppDelegate.toggleSidebar(_:)), "/"))
        view.addItem(item("Show Activity", #selector(AppDelegate.activity(_:)), "."))
        view.addItem(item("Focus Tab Filter", #selector(AppDelegate.focusTabFilter(_:))))
        // AppKit manages this standard item's title and its fn-F equivalent.
        let fullScreen = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.function]
        view.addItem(fullScreen)
    }

    private func buildPaneSubmenu(in view: NSMenu) {
        let pane = submenu("Pane", in: view)
        let splitActions = [
            #selector(AppDelegate.splitLeft(_:)),
            #selector(AppDelegate.splitColumns(_:)),
            #selector(AppDelegate.splitUp(_:)),
            #selector(AppDelegate.splitRows(_:)),
        ]
        let splitKeys: [(String, NSEvent.ModifierFlags)] = [
            (PaneDirection.left.keyEquivalent, [.command, .shift]),
            ("d", .command),
            (PaneDirection.up.keyEquivalent, [.command, .shift]),
            ("d", [.command, .shift]),
        ]
        for (index, direction) in PaneDirection.allCases.enumerated() {
            pane.addItem(item("Split \(direction.label)", splitActions[index], splitKeys[index].0, splitKeys[index].1))
        }
        pane.addItem(hidden(item("Split Right", #selector(AppDelegate.splitColumns(_:)), PaneDirection.right.keyEquivalent, [.command, .shift])))
        pane.addItem(hidden(item("Split Down", #selector(AppDelegate.splitRows(_:)), PaneDirection.down.keyEquivalent, [.command, .shift])))
        pane.addItem(item("Split Best Fit", #selector(AppDelegate.splitBestFit(_:)), "\r"))
        pane.addItem(.separator())
        pane.addItem(item("Float Pane", #selector(AppDelegate.floatPane(_:)), "\r", [.command, .option]))
        pane.addItem(item("New Floating Pane", #selector(AppDelegate.newFloatingPane(_:))))
        pane.addItem(item("Minimize Floating Window", #selector(AppDelegate.minimizeFloating(_:)), "m", [.command, .option]))
        pane.addItem(item("Minimize Floating Windows", #selector(AppDelegate.minimizeAllFloating(_:)), "\r", [.command, .option, .shift]))
        pane.addItem(item("Zoom Pane", #selector(AppDelegate.zoomPane(_:)), "\r", [.command, .shift]))
        pane.addItem(hidden(item("Balance Splits", #selector(AppDelegate.balanceSplits(_:)))))
        pane.addItem(hidden(item("Close Pane", #selector(AppDelegate.closePaneOnly(_:)))))
        pane.addItem(hidden(item("Move Pane to New Tab", #selector(AppDelegate.movePaneToNewTab(_:)))))
        pane.addItem(hidden(item("Move Pane to Tab…", #selector(AppDelegate.movePaneToTab(_:)))))
        let resizeTemplate = item("Resize Pane", #selector(AppDelegate.resizePaneFromShortcut(_:)))
        resizeTemplate.isHidden = true
        pane.addItem(resizeTemplate)
        pane.addItem(.separator())
        for (index, direction) in PaneDirection.allCases.enumerated() {
            let focus = item("Focus \(direction.label)", #selector(AppDelegate.focusPaneDirection(_:)), direction.keyEquivalent, [.command, .option])
            focus.tag = index
            pane.addItem(focus)
        }
        pane.addItem(item("Focus Previous Pane", #selector(AppDelegate.previousPane(_:)), "["))
        pane.addItem(item("Focus Next Pane", #selector(AppDelegate.nextPane(_:)), "]"))
        pane.addItem(.separator())
        for (index, direction) in PaneDirection.allCases.enumerated() {
            let move = item("Move Pane \(direction.label)", #selector(AppDelegate.movePaneDirection(_:)), direction.keyEquivalent, [.command, .option, .shift])
            move.tag = index
            pane.addItem(move)
        }
        if let upKey = UnicodeScalar(NSUpArrowFunctionKey) {
            pane.addItem(hidden(item("Jump to Previous Prompt", #selector(AppDelegate.jumpToPreviousPrompt(_:)), String(upKey))))
        }
        if let downKey = UnicodeScalar(NSDownArrowFunctionKey) {
            pane.addItem(hidden(item("Jump to Next Prompt", #selector(AppDelegate.jumpToNextPrompt(_:)), String(downKey))))
        }
        pane.addItem(hidden(item("Copy Pane ID", #selector(AppDelegate.copyPaneID(_:)))))
        pane.addItem(hidden(item("Clear Terminal", #selector(AppDelegate.clearTerminal(_:)))))
        pane.addItem(hidden(item("Reset Terminal", #selector(AppDelegate.resetTerminal(_:)))))
        pane.addItem(hidden(item("Scroll Page Up", #selector(AppDelegate.scrollFocusedPageUp(_:)))))
        pane.addItem(hidden(item("Scroll Page Down", #selector(AppDelegate.scrollFocusedPageDown(_:)))))
        pane.addItem(hidden(item("Close Other Tabs", #selector(AppDelegate.closeOtherTabs(_:)))))
        pane.addItem(hidden(item("Close Other Panes", #selector(AppDelegate.closeOtherPanes(_:)))))
        pane.addItem(hidden(item("Rename Pane", #selector(AppDelegate.renamePane(_:)))))
        pane.addItem(hidden(item("Relay to Agent…", #selector(AppDelegate.relayToAgent(_:)), "r", [.command, .option])))
        pane.addItem(hidden(item("Copy from Pane", #selector(AppDelegate.copyFromPane(_:)))))
        pane.addItem(hidden(item("Paste into Pane", #selector(AppDelegate.pasteIntoPane(_:)))))
        pane.addItem(hidden(item("Select All in Pane", #selector(AppDelegate.selectAllInPane(_:)))))
    }

    private func buildCustomizeSubmenu(in view: NSMenu) {
        let customization = submenu("Customize View", in: view)
        customization.addItem(item("Change Theme…", #selector(AppDelegate.changeTheme(_:))))
        customization.addItem(.separator())

        let schemes = submenu("Color Scheme", in: customization)
        for scheme in WorkspaceColorScheme.allCases {
            let choice = item(scheme.rawValue.capitalized, #selector(AppDelegate.chooseColorScheme(_:)))
            choice.representedObject = scheme.rawValue
            schemes.addItem(choice)
            if scheme == .auto { schemes.addItem(.separator()) }
        }

        let tabStyles = submenu("Tab Style", in: customization)
        for style in WorkspaceTabStyle.allCases {
            let choice = item(style.label, #selector(AppDelegate.chooseTabStyle(_:)))
            choice.representedObject = style.rawValue
            tabStyles.addItem(choice)
        }

        let paneStyles = submenu("Pane Style", in: customization)
        for style in WorkspacePaneStyle.allCases {
            let choice = item(style.label, #selector(AppDelegate.choosePaneStyle(_:)))
            choice.representedObject = style.rawValue
            paneStyles.addItem(choice)
        }

        let interfaceStyles = submenu("Interface Style", in: customization)
        for style in WorkspaceInterfaceAppearance.Style.allCases {
            let choice = item(style.label, #selector(AppDelegate.chooseInterfaceStyle(_:)))
            choice.representedObject = style.rawValue
            interfaceStyles.addItem(choice)
        }
        interfaceStyles.addItem(.separator())
        interfaceStyles.addItem(item("Tint with theme", #selector(AppDelegate.toggleTintWithTheme(_:))))

        // Chrome button visibility stays reachable from the chrome buttons'
        // context menus; the menu-bar copies are hidden as in Build 1758.
        for button in WorkspaceTabBarButton.allCases {
            let choice = hidden(item(button.label, #selector(AppDelegate.toggleTabButton(_:))))
            choice.representedObject = button.rawValue
            customization.addItem(choice)
        }
        customization.addItem(hidden(item("Show Pane Headers", #selector(AppDelegate.toggleShowPaneHeaders(_:)))))
        for button in WorkspacePaneHeaderButton.allCases {
            let choice = hidden(item(button.label, #selector(AppDelegate.togglePaneButton(_:))))
            choice.representedObject = button.rawValue
            customization.addItem(choice)
        }
    }

    private func buildWindowMenu(in menu: NSMenu) -> NSMenu {
        let window = NSMenu(title: "Window")
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = window
        menu.addItem(windowItem)

        window.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        window.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        window.addItem(hidden(item("Toggle Full Screen", #selector(AppDelegate.toggleWorkspaceFullScreen(_:)), "f", [.control, .command])))
        window.addItem(.separator())
        window.addItem(item("Fugue Diagnostics", #selector(AppDelegate.diagnostics(_:)), ",", [.command, .shift]))
        // Fugue Agents is part of this install (Contents/Applications), not of the menu.
        window.addItem(item("Fugue Agents", #selector(AppDelegate.openFugueDeck(_:))))
        // The server's menu bar icon is the "Fugue Server" helper's: its settings window, and this
        // Mac's pairing QR code (Settings › Remote Hosts), are reached from here too.
        window.addItem(item("Fugue Server Settings…", #selector(AppDelegate.openServerSettings(_:))))
        window.addItem(item("Pair Mobile Device…", #selector(AppDelegate.pairMobileDevice(_:))))
        window.addItem(item("Copy Version Info", #selector(AppDelegate.copyVersionInfo(_:))))
        window.addItem(item("Copy Debug Info", #selector(AppDelegate.copyDebugInfo(_:))))
        window.addItem(.separator())
        // Show ⌃⇧⇥ (a Tab equivalent). The workspace resolves Control-(Shift-)Tab by
        // key code before menu matching, which would otherwise ignore Shift for Tab.
        window.addItem(item("Show Previous Tab", #selector(AppDelegate.previousTab(_:)), "\t", [.control, .shift]))
        window.addItem(item("Show Next Tab", #selector(AppDelegate.nextTab(_:)), "\t", .control))
        window.addItem(hidden(item("Show Next Tab", #selector(AppDelegate.nextTab(_:)), "}", [.command, .shift])))
        window.addItem(hidden(item("Show Previous Tab", #selector(AppDelegate.previousTab(_:)), "{", [.command, .shift])))
        if let pageUp = UnicodeScalar(NSPageUpFunctionKey) {
            window.addItem(item("Move Tab Backward", #selector(AppDelegate.moveTabLeft(_:)), String(pageUp), [.control, .shift]))
        }
        if let pageDown = UnicodeScalar(NSPageDownFunctionKey) {
            window.addItem(item("Move Tab Forward", #selector(AppDelegate.moveTabRight(_:)), String(pageDown), [.control, .shift]))
        }
        window.addItem(.separator())
        window.addItem(item("Previous Session", #selector(AppDelegate.previousSession(_:))))
        window.addItem(item("Next Session", #selector(AppDelegate.nextSession(_:))))
        window.addItem(hidden(item("Collapse Session", #selector(AppDelegate.collapseSession(_:)))))
        window.addItem(hidden(item("Collapse Other Sessions", #selector(AppDelegate.collapseOtherSessions(_:)))))
        window.addItem(hidden(item("Expand Session", #selector(AppDelegate.expandSession(_:)))))
        for index in 0..<9 {
            let tab = hidden(item(index == 8 ? "Last Tab" : "Tab \(index + 1)", #selector(AppDelegate.chooseTab(_:)), String(index + 1)))
            tab.tag = index == 8 ? -1 : index
            window.addItem(tab)
        }
        window.addItem(.separator())
        let bringAll = NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        bringAll.target = NSApp
        window.addItem(bringAll)
        return window
    }

    private func buildHelpMenu(in menu: NSMenu) -> NSMenu {
        let help = NSMenu(title: "Help")
        let helpItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        helpItem.submenu = help
        menu.addItem(helpItem)
        help.addItem(item("Fugue Help", #selector(AppDelegate.showFugueHelp(_:)), "?"))
        return help
    }

    private func installShortcutController(on menu: WorkspaceMenu, delegate: AppDelegate) {
        let shortcutDefaults = delegate.preferredDefaults()
        var configurationURL: URL? = delegate.configurationURLOverride
            ?? (delegate.loadStartupConfiguration && delegate.preferencesOverride == nil
                ? ShortcutController.defaultConfigurationURL()
                : nil)
        #if DEBUG
        if delegate.loadStartupConfiguration,
           let flag = CommandLine.arguments.firstIndex(of: "--debug-socket"),
           CommandLine.arguments.indices.contains(flag + 1) {
            configurationURL = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
                .deletingLastPathComponent()
                .appendingPathComponent("init.lua")
        }
        #endif
        let controller = ShortcutController(menu: menu, defaults: shortcutDefaults, configurationURL: configurationURL)
        controller.isAvailable = { [weak delegate] item in delegate?.canDispatchRecordedShortcut(item) ?? false }
        controller.dispatch = { [weak delegate] item in delegate?.dispatchRecordedShortcut(item) ?? false }
        controller.forwardUnbound = { [weak delegate] event in
            if let terminal = delegate?.windowContext().key?.firstResponder as? TerminalView {
                terminal.keyDown(with: event)
            }
        }
        controller.sendKey = { [weak delegate] binding in delegate?.active?.focusedPane?.sendKey(binding) ?? false }
        LuaConfigurationHost.call = { [weak delegate] method, args in
            guard let delegate else { throw LocalControlFailure("Fugue is closing") }
            return try LocalControlRouter(delegate).call(method, args)
        }
        controller.isEditingText = { [weak delegate] in
            let responder = delegate?.windowContext().key?.firstResponder
            return responder is NSTextView || responder is NSTextField
        }
        controller.context = { [weak delegate] in
            // the ctx: session_id, block_id, client_id, origin and server.
            var value: [String: ConfigurationValue] = [
                "origin": .string("key"),
                "client_id": .string(AppDelegate.clientID),
                "server": .string("local"),
            ]
            if let model = delegate?.active {
                value["session_id"] = .string("session:" + model.controlID.uuidString)
            }
            if let pane = delegate?.active?.focusedPane {
                value["block_id"] = .string("block:" + pane.id.uuidString)
            }
            return value
        }
        menu.shortcuts = controller
        let hotKey: GlobalVisibilityHotKey? = delegate.loadStartupConfiguration
            ? GlobalVisibilityHotKey(controller: controller) { [weak delegate] in delegate?.toggleVisibility(nil) }
            : nil
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak delegate] event in
            guard let delegate else { return event }
            return delegate.filterShortcutEvent(event)
        }
        delegate.installShortcutRuntime(controller: controller, visibilityHotKey: hotKey, monitor: monitor)
        if delegate.loadStartupConfiguration {
            controller.reloadConfiguration()
        }
    }
}
