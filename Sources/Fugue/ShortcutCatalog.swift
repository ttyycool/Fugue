import Foundation

/// Settings › Shortcuts follows installed reference version 0.1.0 (1758)
/// (`Fixtures/reference-1758/settings-Shortcuts-list.txt`): its sections, order and
/// titles. Remote, server and update actions are left out.
enum ShortcutCatalog {
    enum Item: Hashable {
        /// A recordable native action, optionally retitled.
        case action(String, String? = nil, detail: String? = nil)
        /// An action that takes arguments; its rows are the bindable variants.
        case group(String, [Variant])
        /// An action bound only with arguments from the configuration file.
        case argumentsOnly(String)
    }
    struct Variant: Hashable {
        let id: String?; let argument: String; let fixedKey: String?
        /// Argument rows (Go to Tab, Send Key) show their key; they are not recorded here.
        var readOnly: Bool { fixedKey != nil || argument.hasPrefix("index:") }
    }

    static let sections: [(title: String, items: [Item])] = [
        ("Global", [.action("toggleVisibility", "Toggle Visibility", detail: "Works from any app: shows Fugue, or hides it when it's in front.")]),
        ("Window", [.action("newWindow"), .action("closeWindow"), .action("toggleFullScreen", "Toggle Full Screen"), .action("closePane", "Close")]),
        ("App", [.action("palette", "Command Palette…"), .action("settings", "Settings…"), .action("diagnostics", "Fugue Diagnostics"),
                 .action("openOnboarding"), .action("grantPermissions"), .action("copyVersionInfo"), .action("copyDebugInfo"),
                 .action("installUpdate"), .action("relaunchUpdateWhenIdle"),
                 .action("dismissNotice"), .action("changeShortcut"), .action("installAgents")]),
        ("Session", [.action("newSession"), .action("changeSession", "Change Session…"), .argumentsOnly("Go to Session"),
                     .action("nextSession"), .action("previousSession"), .action("renameWorkspace", "Rename Session"), .action("closeSession"),
                     .action("refreshSessions"), .action("collapseSession", "Collapse Session"), .action("expandSession"), .action("collapseOtherSessions")]),
        ("Tab", [.action("newTab"), .action("closeTab"), .action("renameTab", "Rename Tab"), .action("nextTab", "Show Next Tab"), .action("previousTab", "Show Previous Tab"),
                 .group("Go to Tab", (0..<8).map { Variant(id: "chooseTab.\($0)", argument: "index: \($0 + 1)", fixedKey: nil) } + [Variant(id: "chooseTab.-1", argument: "index: -1", fixedKey: nil)]),
                 .group("Move Tab", [Variant(id: "moveTabLeft", argument: "Move Tab Backward", fixedKey: nil), Variant(id: "moveTabRight", argument: "Move Tab Forward", fixedKey: nil)]),
                 .action("moveTabToWindow", "Move Tab to New Window")]),
        ("Pane", [.group("Split Pane", [Variant(id: "splitLeft", argument: "Split Pane Left", fixedKey: nil), Variant(id: "splitColumns", argument: "Split Pane Right", fixedKey: nil),
                                        Variant(id: "splitUp", argument: "Split Pane Up", fixedKey: nil), Variant(id: "splitRows", argument: "Split Pane Down", fixedKey: nil),
                                        Variant(id: "splitBestFit", argument: "Split Pane Best Fit", fixedKey: nil)]),
                  .group("Focus Pane", (0..<4).map { Variant(id: "focusPaneDirection.\($0)", argument: "Focus Pane " + PaneDirection.allCases[$0].label, fixedKey: nil) } +
                         [Variant(id: "nextPane", argument: "Focus Next Pane", fixedKey: nil), Variant(id: "previousPane", argument: "Focus Previous Pane", fixedKey: nil)]),
                  .group("Move Pane", (0..<4).map { Variant(id: "movePaneDirection.\($0)", argument: "Move Pane " + PaneDirection.allCases[$0].label, fixedKey: nil) }),
                  .action("floatPane", "Float Pane"), .action("minimizeFloating"), .action("minimizeAllFloating"), .action("zoomPane", "Zoom Pane"),
                  .action("closePaneOnly", "Close Pane"), .action("balanceSplits", "Balance Splits"), .argumentsOnly("Resize Pane"),
                  .action("movePaneToNewTab", "Move Pane to New Tab"), .action("movePaneToTab", "Move Pane to Tab…"),
                  .action("goToDirectory"), .action("insertPath"), .action("copyPaneID"),
                  .group("Send Key", [Variant(id: nil, argument: "key: ctrl+u", fixedKey: "⌘⌫"), Variant(id: nil, argument: "key: ctrl+a", fixedKey: "⌘←"),
                                      Variant(id: nil, argument: "key: ctrl+e", fixedKey: "⌘→"), Variant(id: nil, argument: "key: alt+b", fixedKey: "⌥←"),
                                      Variant(id: nil, argument: "key: alt+f", fixedKey: "⌥→")]),
                  .argumentsOnly("Send Key to Server"),
                  .action("jumpToPreviousPrompt"), .action("jumpToNextPrompt"), .action("clearTerminal"), .action("resetTerminal")]),
        ("Keys", [.argumentsOnly("Enter Mode"), .argumentsOnly("Exit Mode"), .argumentsOnly("Exit All Modes")]),
        ("Find", [.action("find", "Find…"), .action("findOlder", "Find Next"), .action("findNewer", "Find Previous")]),
        ("View", [.action("largerFont", "Increase Font Size"), .action("smallerFont", "Decrease Font Size"), .action("resetFont", "Reset Font Size"),
                  .action("toggleSidebar", "Toggle Sidebar"), .action("activity", "Toggle Activity"), .action("showActivityBySession"), .action("showActivityByPriority"),
                  .action("focusTabFilter"), .action("toggleTabStyle", "Toggle Tab Style"), .action("changeTheme", "Change Theme…"),
                  .argumentsOnly("Import Theme File"), .argumentsOnly("Switch Appearance Mode"),
                  .action("copyConfigurationPath", "Copy Config File Path"), .action("reloadConfiguration", "Reload Config")])
    ]

    /// The Change Shortcut palette page (Build 1853): no Global section; Toggle Visibility
    /// follows Grant System Permissions in App.
    static var paletteSections: [(title: String, items: [Item])] {
        let global = sections.first { $0.title == "Global" }?.items ?? []
        return sections.filter { $0.title != "Global" }.map { section in
            guard section.title == "App" else { return section }
            return (section.title, section.items.flatMap { item -> [Item] in
                if case .action("grantPermissions", _, _) = item { return [item] + global }
                return [item]
            })
        }
    }
    /// Native action identities the catalog lists; other native menu actions
    /// (Hide, Quit, Minimize, …) are not shortcut settings.
    static let listedIDs: Set<String> = Set(sections.flatMap { $0.items.flatMap { item -> [String] in
        switch item {
        case .action(let id, _, _): return [id]
        case .group(_, let variants): return variants.compactMap(\.id)
        case .argumentsOnly: return []
        }
    } })
    static func title(for id: String) -> String? {
        for section in sections { for item in section.items {
            switch item {
            case .action(let candidate, let title, _) where candidate == id: return title
            case .group(_, let variants): if let variant = variants.first(where: { $0.id == id }) { return variant.argument.hasPrefix("index:") ? nil : variant.argument }
            default: continue
            }
        } }
        return nil
    }
    static func matches(_ text: String, filter: String) -> Bool {
        let words = filter.lowercased().split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { text.lowercased().contains($0) }
    }
}
