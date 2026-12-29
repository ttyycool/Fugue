import SwiftUI

// The sidebar's right-click menus, laid out as Fugue's sidebar lays out its own
// (`WorkspaceContextMenuBuilder.makeTabMenu`, `makeGroupHeaderMenu`, `makeSidebarBackgroundMenu`,
// `SidebarHostHeaderView` and `DisconnectedHostRowView` in Fugue): the same items, in the same
// order and groups, with Fugue's Chinese titles. What only Deck has (pins, its own drafts, Focus
// in Terminal) sits in a group of its own before the closing items. Each menu is built as data
// first, so tests can read it, then drawn by `DeckMenuContent`.

/// What a terminal tab's menu needs to know (`DeckStore.tabMenuState`).
public struct DeckTabMenuState: Equatable {
    public struct Destination: Equatable {
        public var sessionID: String
        public var name: String
    }

    /// The tab can be muted and moved: its fugue-server (this Mac's or a remote host's) is
    /// connected.
    public var viaFugue = false
    /// Mute Tab is offered: the server keeps the tab's mute (`agent_meta.v1`).
    public var canMute = true
    public var isMuted = false
    /// Fugue's Web Shell is on: the menu offers Copy Web Shell Link, as Fugue's does.
    public var offersWebShellLink = false
    public var canMoveUp = false
    public var canMoveDown = false
    /// Fugue's other sessions, for Move Tab to.
    public var destinations: [Destination] = []
    /// Fugue's Move Tab to ▸ New Session: not for a session's only tab.
    public var canMoveToNewSession = false
    /// The panes in the tab: Close Pane is offered from two on.
    public var paneCount = 1

    public init() {}
}

/// What a session header's menu needs to know (`DeckStore.sessionMenuState`).
public struct DeckSessionMenuState: Equatable {
    /// The session's fugue-server is connected, so it can be moved.
    public var viaFugue = false
    public var canMoveUp = false
    public var canMoveDown = false

    public init() {}
}

/// A keyboard shortcut a menu item shows, as Fugue's items show theirs.
public struct DeckMenuShortcut: Equatable {
    public var key: Character
    public var shift = false

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(key), modifiers: shift ? [.command, .shift] : .command)
    }
}

public struct DeckMenuItem<Action: Equatable>: Equatable {
    public var title: String
    public var symbol: String?
    public var action: Action
    public var isEnabled = true
    public var isDestructive = false
    /// A setting: drawn with a check mark when on. Nil for an action.
    public var isChecked: Bool? = nil
    public var shortcut: DeckMenuShortcut?
}

public indirect enum DeckMenuEntry<Action: Equatable>: Equatable {
    case item(DeckMenuItem<Action>)
    case submenu(title: String, symbol: String?, isEnabled: Bool, entries: [DeckMenuEntry<Action>])
    case divider

    /// One line per entry, for tests: `—` for a divider, `!` before a destructive item, `(off)`
    /// after a disabled one, `✓` before a checked one, a submenu's entries after `▸`.
    public var outline: String {
        switch self {
        case .divider:
            return "—"
        case .item(let item):
            return (item.isChecked == true ? "✓" : "") + (item.isDestructive ? "!" : "") + item.title + (item.isEnabled ? "" : " (off)")
        case .submenu(let title, _, let enabled, let entries):
            return title + (enabled ? "" : " (off)") + " ▸ [" + entries.map(\.outline).joined(separator: ", ") + "]"
        }
    }
}

extension Array {
    /// The menu's outline, one string per entry (`DeckMenuEntry.outline`).
    public func menuOutline<Action>() -> [String] where Element == DeckMenuEntry<Action> {
        map(\.outline)
    }
}

/// Builds each sidebar menu.
public enum DeckSidebarMenus {
    private static func item<A>(
        _ title: String, _ symbol: String? = nil, _ action: A,
        enabled: Bool = true, destructive: Bool = false, checked: Bool? = nil, shortcut: DeckMenuShortcut? = nil
    ) -> DeckMenuEntry<A> {
        .item(DeckMenuItem(
            title: title, symbol: symbol, action: action,
            isEnabled: enabled, isDestructive: destructive, isChecked: checked, shortcut: shortcut
        ))
    }

    /// Drops dividers at either end and doubled ones, as a menu built from optional groups needs.
    static func tidy<A>(_ entries: [DeckMenuEntry<A>]) -> [DeckMenuEntry<A>] {
        var result: [DeckMenuEntry<A>] = []
        for entry in entries {
            if case .divider = entry {
                if result.isEmpty { continue }
                if case .divider? = result.last { continue }
            }
            result.append(entry)
        }
        if case .divider? = result.last { result.removeLast() }
        return result
    }

    // MARK: Terminal tab (Fugue's tab menu)

    public enum TabAction: Equatable {
        case rename, toggleMute, copyWebShellLink, moveUp, moveDown
        case moveToSession(String), moveToNewSession
        case focusInTerminal, togglePin, copyDirectory, revealInFinder
        case closePane, closeTab
    }

    public struct TabContext: Equatable {
        public var state: DeckTabMenuState
        /// The sidebar is filtered: Fugue then does not reorder tabs.
        public var isFiltering = false
        public var canFocusInTerminal = false
        public var isPinned = false
        public var directory: String?
        /// The directory is on this Mac.
        public var canRevealInFinder = false

        public init(
            state: DeckTabMenuState, isFiltering: Bool = false, canFocusInTerminal: Bool = false,
            isPinned: Bool = false, directory: String? = nil, canRevealInFinder: Bool = false
        ) {
            self.state = state
            self.isFiltering = isFiltering
            self.canFocusInTerminal = canFocusInTerminal
            self.isPinned = isPinned
            self.directory = directory
            self.canRevealInFinder = canRevealInFinder
        }
    }

    /// Fugue: Rename Tab…, Mute Tab, Copy Web Shell Link (while Web Shell is on); — Move Tab Up,
    /// Move Tab Down, Move Tab to ▸; — Close Pane, Close Tab. Deck adds Focus in Terminal, its pin
    /// and the directory items before the last group.
    public static func tabMenu(_ context: TabContext) -> [DeckMenuEntry<TabAction>] {
        let state = context.state
        var entries: [DeckMenuEntry<TabAction>] = [item("重命名标签页…", nil, .rename)]
        if state.viaFugue {
            if state.canMute {
                entries.append(state.isMuted
                    ? item("取消静音标签页", "speaker.wave.2", .toggleMute)
                    : item("静音标签页", "speaker.slash", .toggleMute))
            }
            if state.offersWebShellLink {
                entries.append(item("复制 Web Shell 链接", "link", .copyWebShellLink))
            }
            let canReorder = !context.isFiltering
            var destinations: [DeckMenuEntry<TabAction>] = state.destinations.map {
                item($0.name, nil, .moveToSession($0.sessionID))
            }
            if !destinations.isEmpty { destinations.append(.divider) }
            destinations.append(item("新建会话", "rectangle.stack.badge.plus", .moveToNewSession, enabled: state.canMoveToNewSession))
            entries += [
                .divider,
                item("上移标签页", "arrow.up.square", .moveUp, enabled: canReorder && state.canMoveUp),
                item("下移标签页", "arrow.down.square", .moveDown, enabled: canReorder && state.canMoveDown),
                .submenu(title: "将标签页移到", symbol: nil, isEnabled: true, entries: destinations),
            ]
        }
        entries.append(.divider)
        if context.canFocusInTerminal {
            entries.append(item("在 Terminal 中聚焦", "macwindow", .focusInTerminal))
        }
        entries.append(context.isPinned
            ? item("取消置顶", "pin.slash", .togglePin)
            : item("置顶标签页", "pin", .togglePin))
        if context.directory != nil {
            entries.append(item("复制工作目录", "doc.on.doc", .copyDirectory))
            if context.canRevealInFinder {
                entries.append(item("在 Finder 中显示", "folder", .revealInFinder))
            }
        }
        entries.append(.divider)
        if state.paneCount > 1 {
            entries.append(item("关闭窗格", "xmark", .closePane, destructive: true))
        }
        entries.append(item("关闭标签页", nil, .closeTab, destructive: true))
        return tidy(entries)
    }

    // MARK: Deck's tab not yet started

    public enum PendingTabAction: Equatable { case rename, close }

    /// Fugue's tab menu, with what a tab that runs nothing yet can do.
    public static func pendingTabMenu() -> [DeckMenuEntry<PendingTabAction>] {
        [item("重命名标签页…", nil, .rename), .divider, item("关闭标签页", nil, .close, destructive: true)]
    }

    // MARK: Session header (Fugue's group header menu)

    public enum SessionAction: Equatable {
        case newTab, rename, moveUp, moveDown
        case close
    }

    public struct SessionContext: Equatable {
        public var state: DeckSessionMenuState
        public var isFiltering = false

        public init(state: DeckSessionMenuState, isFiltering: Bool = false) {
            self.state = state
            self.isFiltering = isFiltering
        }
    }

    /// Fugue: New Tab in Session; — Rename Session…; — Move Session Up, Move Session Down;
    /// — Close Session. (A remote host's actions are on its section header.)
    public static func sessionMenu(_ context: SessionContext) -> [DeckMenuEntry<SessionAction>] {
        let state = context.state
        var entries: [DeckMenuEntry<SessionAction>] = [
            item("在会话中新建标签页", nil, .newTab),
            .divider,
            item("重命名会话…", nil, .rename),
        ]
        if state.viaFugue {
            entries += [
                .divider,
                item("上移会话", "arrow.up.square", .moveUp, enabled: !context.isFiltering && state.canMoveUp),
                item("下移会话", "arrow.down.square", .moveDown, enabled: !context.isFiltering && state.canMoveDown),
            ]
        }
        entries.append(.divider)
        entries.append(item("关闭会话", nil, .close, destructive: true))
        return tidy(entries)
    }

    // MARK: A remote host's section header

    public enum DeckHostAction: Equatable { case newSession, editHost, reconnect, togglePeerControl, remove }

    /// Fugue's host header (`SidebarHostHeaderView`) for a host this Mac's server keeps: New Session
    /// on <host>, Edit Host…; — Reconnect, Allow this host to control this Mac's terminals, Remove
    /// Host. `canEdit` is false while the list is read from Deck's own copy (an older server).
    public static func deckHostMenu(name: String, isConnected: Bool, allowsPeerControl: Bool, includeNewSession: Bool = true,
                                    canEdit: Bool = true) -> [DeckMenuEntry<DeckHostAction>] {
        var entries: [DeckMenuEntry<DeckHostAction>] = []
        if includeNewSession && isConnected {
            entries.append(item("新建会话于 \(name)", "rectangle.stack.badge.plus", .newSession))
        }
        entries.append(item("编辑主机…", "pencil", .editHost, enabled: canEdit))
        entries += [
            .divider,
            item("重新连接", "arrow.clockwise", .reconnect),
            item("允许此主机控制本 Mac 的终端", nil, .togglePeerControl, enabled: canEdit, checked: allowsPeerControl),
            item("移除主机", "trash", .remove, enabled: canEdit, destructive: true),
        ]
        return tidy(entries)
    }

    // MARK: Sidebar background (Fugue's sidebar background menu)

    public enum NewSessionTarget: Equatable {
        case thisMac
        /// One of the remote hosts (this Mac's server keeps the list).
        case deckHost(String)
    }

    public enum BackgroundAction: Equatable {
        case newTab, renameSession, closeSession, newSession
        case newSessionOn(NewSessionTarget)
        case addRemoteHost
    }

    public struct HostChoice: Equatable {
        public var target: NewSessionTarget
        public var name: String
        public var isOnline: Bool

        public init(target: NewSessionTarget, name: String, isOnline: Bool) {
            self.target = target
            self.name = name
            self.isOnline = isOnline
        }
    }

    /// Fugue: New Tab; — Rename Session…, Close Session; — New Session, New Session on Host ▸
    /// (This Mac, each host, "(离线)" when offline), Add Remote Host…. Fugue's Customize View ▸ is
    /// about its own tab and pane styles, which Deck does not have.
    ///
    /// Rename Session… and Close Session act on the selected tab's session, as Fugue's act on the
    /// session its window shows. Fugue's window makes that plain; Deck's sidebar lists every
    /// session alike, so the items name it (`currentSession`), and are off with none selected.
    public static func backgroundMenu(currentSession: String?, remoteHosts: [HostChoice]) -> [DeckMenuEntry<BackgroundAction>] {
        let named = currentSession.map { "「\(menuName($0))」" } ?? ""
        let hasCurrentSession = currentSession != nil
        var entries: [DeckMenuEntry<BackgroundAction>] = [
            item("新建标签页", "plus", .newTab, shortcut: DeckMenuShortcut(key: "t")),
            .divider,
            item("重命名会话\(named)…", nil, .renameSession, enabled: hasCurrentSession),
            item("关闭会话\(named)", nil, .closeSession, enabled: hasCurrentSession, destructive: true),
            .divider,
            item("新建会话", "rectangle.stack.badge.plus", .newSession, shortcut: DeckMenuShortcut(key: "n", shift: true)),
        ]
        if !remoteHosts.isEmpty {
            var hosts: [DeckMenuEntry<BackgroundAction>] = [item("此 Mac", "laptopcomputer", .newSessionOn(.thisMac))]
            hosts += remoteHosts.map { host in
                item(host.isOnline ? host.name : "\(host.name) (离线)", "globe", .newSessionOn(host.target))
            }
            entries.append(.submenu(title: "在指定主机新建会话", symbol: "globe", isEnabled: true, entries: hosts))
        }
        entries.append(item("添加远程主机…", DeckSymbolImage.globeBadgePlus, .addRemoteHost))
        return entries
    }

    /// A name as a menu title quotes it: one line, long ones cut short.
    static func menuName(_ name: String, limit: Int = 24) -> String {
        let line = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)) + "…"
    }
}

// MARK: - Drawing

/// Draws a menu built by `DeckSidebarMenus` inside `.contextMenu` or `Menu`.
struct DeckMenuContent<Action: Equatable>: View {
    let entries: [DeckMenuEntry<Action>]
    let perform: (Action) -> Void

    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .divider:
                Divider()
            case .item(let item):
                itemView(item)
            case .submenu(let title, let symbol, let enabled, let children):
                Menu {
                    AnyView(DeckMenuContent(entries: children, perform: perform))
                } label: {
                    DeckMenuLabel(title: title, symbol: symbol)
                }
                .disabled(!enabled)
            }
        }
    }

    @ViewBuilder
    private func itemView(_ item: DeckMenuItem<Action>) -> some View {
        let action = item.action
        if let checked = item.isChecked {
            Toggle(isOn: Binding(get: { checked }, set: { _ in perform(action) })) {
                Text(item.title)
            }
            .disabled(!item.isEnabled)
        } else {
            let button = Button(role: item.isDestructive ? .destructive : nil) {
                perform(action)
            } label: {
                DeckMenuLabel(title: item.title, symbol: item.symbol)
            }
            .disabled(!item.isEnabled)
            if let shortcut = item.shortcut {
                button.keyboardShortcut(shortcut.keyboardShortcut)
            } else {
                button
            }
        }
    }
}

private struct DeckMenuLabel: View {
    let title: String
    let symbol: String?

    var body: some View {
        if let symbol {
            if symbol == DeckSymbolImage.globeBadgePlus {
                Label {
                    Text(title)
                } icon: {
                    Image(nsImage: DeckSymbolImage.globeBadgePlusImage(pointSize: 13, bold: false))
                }
            } else {
                Label(title, systemImage: symbol)
            }
        } else {
            Text(title)
        }
    }
}
