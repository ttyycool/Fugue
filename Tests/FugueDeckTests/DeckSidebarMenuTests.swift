import XCTest
@testable import FugueDeck

/// Deck's sidebar menus against Fugue's (the terminal app's sidebar): the same items, in the same
/// order and groups, with Fugue's Chinese titles (zh-Hans `Localizable.strings`). In an outline,
/// `—` is a divider, `!` marks a destructive item, `(off)` a disabled one, `▸ [...]` a submenu.
final class DeckSidebarMenuTests: XCTestCase {
    private func fugueTab(
        muted: Bool = false, webShell: Bool = false, up: Bool = true, down: Bool = true, panes: Int = 1,
        destinations: [DeckTabMenuState.Destination] = [.init(sessionID: "s2", name: "beta")],
        newSession: Bool = true
    ) -> DeckTabMenuState {
        var state = DeckTabMenuState()
        state.viaFugue = true
        state.isMuted = muted
        state.offersWebShellLink = webShell
        state.canMoveUp = up
        state.canMoveDown = down
        state.paneCount = panes
        state.destinations = destinations
        state.canMoveToNewSession = newSession
        return state
    }

    /// Fugue `makeTabMenu` (sidebar): Rename Tab…, Mute Tab, [Copy Web Shell Link while Web Shell
    /// is on]; — Move Tab Up, Move Tab Down, Move Tab to ▸ [sessions, —, New Session];
    /// — [Close Pane], Close Tab. Deck's own items (Focus in Terminal, pin, directory) form one
    /// group before the closing group.
    func testTabMenuMatchesFuguesTabMenu() {
        let full = DeckSidebarMenus.tabMenu(.init(
            state: fugueTab(webShell: true), canFocusInTerminal: true, directory: "/tmp/x", canRevealInFinder: true
        ))
        XCTAssertEqual(full.menuOutline(), [
            "重命名标签页…",
            "静音标签页",
            "复制 Web Shell 链接",
            "—",
            "上移标签页",
            "下移标签页",
            "将标签页移到 ▸ [beta, —, 新建会话]",
            "—",
            "在 Terminal 中聚焦",
            "置顶标签页",
            "复制工作目录",
            "在 Finder 中显示",
            "—",
            "!关闭标签页",
        ])
        guard case .submenu(_, _, _, let destinations) = full[6],
              case .item(let first) = destinations[0] else { return XCTFail("Move Tab to") }
        XCTAssertEqual(first.action, .moveToSession("s2"))
        guard case .item(let link) = full[2] else { return XCTFail("Copy Web Shell Link") }
        XCTAssertEqual(link.action, .copyWebShellLink)
        XCTAssertEqual(link.symbol, "link")

        // Muted, at the top, a session's only tab, split into two panes, pinned, filtered.
        let edge = DeckSidebarMenus.tabMenu(.init(
            state: fugueTab(muted: true, up: false, down: true, panes: 2, destinations: [], newSession: false),
            isFiltering: false, isPinned: true, directory: "/home/x", canRevealInFinder: false
        ))
        XCTAssertEqual(edge.menuOutline(), [
            "重命名标签页…",
            "取消静音标签页",
            "—",
            "上移标签页 (off)",
            "下移标签页",
            "将标签页移到 ▸ [新建会话 (off)]",
            "—",
            "取消置顶",
            "复制工作目录",
            "—",
            "!关闭窗格",
            "!关闭标签页",
        ])
        // Fugue does not reorder a filtered sidebar.
        let filtered = DeckSidebarMenus.tabMenu(.init(state: fugueTab(), isFiltering: true))
        XCTAssertTrue(filtered.menuOutline().contains("上移标签页 (off)"))
        XCTAssertTrue(filtered.menuOutline().contains("下移标签页 (off)"))
        // Deck's own server: no Fugue to mute or move the tab.
        XCTAssertEqual(DeckSidebarMenus.tabMenu(.init(state: DeckTabMenuState())).menuOutline(),
                       ["重命名标签页…", "—", "置顶标签页", "—", "!关闭标签页"])
    }

    func testPendingTabMenu() {
        XCTAssertEqual(DeckSidebarMenus.pendingTabMenu().menuOutline(), ["重命名标签页…", "—", "!关闭标签页"])
    }

    /// Fugue `makeGroupHeaderMenu`: New Tab in Session; — Rename Session…; — Move Session Up,
    /// Move Session Down; — Close Session. (A host's actions are on its section header.)
    func testSessionMenuMatchesFuguesGroupHeaderMenu() {
        var state = DeckSessionMenuState()
        state.viaFugue = true
        state.canMoveUp = false
        state.canMoveDown = true
        XCTAssertEqual(DeckSidebarMenus.sessionMenu(.init(state: state)).menuOutline(), [
            "在会话中新建标签页",
            "—",
            "重命名会话…",
            "—",
            "上移会话 (off)",
            "下移会话",
            "—",
            "!关闭会话",
        ])
        XCTAssertEqual(DeckSidebarMenus.sessionMenu(.init(state: state, isFiltering: true)).menuOutline(), [
            "在会话中新建标签页",
            "—",
            "重命名会话…",
            "—",
            "上移会话 (off)",
            "下移会话 (off)",
            "—",
            "!关闭会话",
        ])
        // A session Deck has not started in Fugue yet.
        XCTAssertEqual(DeckSidebarMenus.sessionMenu(.init(state: DeckSessionMenuState())).menuOutline(),
                       ["在会话中新建标签页", "—", "重命名会话…", "—", "!关闭会话"])
    }

    /// A remote host's header (Fugue's `SidebarHostHeaderView`): New Session on <host>, Edit Host…;
    /// — Reconnect, Allow this host to control this Mac's terminals, Remove Host. Editing is off
    /// while the list is Deck's own old copy (this Mac's server too old to keep it).
    func testDeckHostMenu() {
        XCTAssertEqual(
            DeckSidebarMenus.deckHostMenu(name: "Devbox", isConnected: true, allowsPeerControl: true).menuOutline(),
            ["新建会话于 Devbox", "编辑主机…", "—", "重新连接", "✓允许此主机控制本 Mac 的终端", "!移除主机"]
        )
        XCTAssertEqual(
            DeckSidebarMenus.deckHostMenu(name: "Devbox", isConnected: false, allowsPeerControl: false).menuOutline(),
            ["编辑主机…", "—", "重新连接", "允许此主机控制本 Mac 的终端", "!移除主机"]
        )
        XCTAssertEqual(
            DeckSidebarMenus.deckHostMenu(name: "Devbox", isConnected: true, allowsPeerControl: false, canEdit: false).menuOutline(),
            ["新建会话于 Devbox", "编辑主机… (off)", "—", "重新连接", "允许此主机控制本 Mac 的终端 (off)", "!移除主机 (off)"]
        )
    }

    /// Fugue `makeSidebarBackgroundMenu`: New Tab; — Rename Session…, Close Session; — New Session,
    /// New Session on Host ▸ [This Mac, hosts], Add Remote Host…. (Customize View ▸ is Fugue's own
    /// tab and pane styling.) Rename and Close act on the selected tab's session, as Fugue's act on
    /// the session its window shows; Deck names it, since its sidebar lists every session alike.
    func testBackgroundMenuMatchesFuguesSidebarBackgroundMenu() {
        let menu = DeckSidebarMenus.backgroundMenu(currentSession: "qa-main", remoteHosts: [
            .init(target: .deckHost("h1"), name: "DevBox", isOnline: true),
            .init(target: .deckHost("h2"), name: "Old", isOnline: false),
        ])
        XCTAssertEqual(menu.menuOutline(), [
            "新建标签页",
            "—",
            "重命名会话「qa-main」…",
            "!关闭会话「qa-main」",
            "—",
            "新建会话",
            "在指定主机新建会话 ▸ [此 Mac, DevBox, Old (离线)]",
            "添加远程主机…",
        ])
        guard case .item(let newTab) = menu[0] else { return XCTFail("New Tab") }
        XCTAssertEqual(newTab.shortcut, DeckMenuShortcut(key: "t"))
        // No tab selected: nothing to name, nothing to act on.
        XCTAssertEqual(
            DeckSidebarMenus.backgroundMenu(currentSession: nil, remoteHosts: []).menuOutline(),
            ["新建标签页", "—", "重命名会话… (off)", "!关闭会话 (off)", "—", "新建会话", "添加远程主机…"]
        )
        // A long or multi-line name is cut to one short line.
        let long = DeckSidebarMenus.backgroundMenu(currentSession: "a very long session name\nthat goes on and on", remoteHosts: [])
        XCTAssertEqual(long.menuOutline()[2], "重命名会话「a very long session nam…」…")
    }

    /// Every title Deck takes from Fugue is Fugue's zh-Hans string for it.
    func testTitlesAreFuguesChineseStrings() throws {
        let fugueStrings: [String: String] = [
            "Rename Tab…": "重命名标签页…", "Mute Tab": "静音标签页", "Unmute Tab": "取消静音标签页",
            "Copy Web Shell Link": "复制 Web Shell 链接",
            "Move Tab Up": "上移标签页", "Move Tab Down": "下移标签页", "Move Tab to": "将标签页移到",
            "New Session": "新建会话", "New Window": "新建窗口", "Close Pane": "关闭窗格", "Close Tab": "关闭标签页",
            "New Tab in Session": "在会话中新建标签页", "Rename Session…": "重命名会话…",
            "Move Session Up": "上移会话", "Move Session Down": "下移会话", "Edit Host…": "编辑主机…",
            "Disconnect Host": "断开主机", "Remove Host": "移除主机", "Close Session": "关闭会话",
            "Reconnect": "重新连接", "New Tab": "新建标签页", "New Session on Host": "在指定主机新建会话",
            "This Mac": "此 Mac", "Add Remote Host…": "添加远程主机…",
        ]
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Fugue/Localization/zh-Hans.lproj/Localizable.strings")
        let strings = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String])
        for (english, chinese) in fugueStrings {
            XCTAssertEqual(strings[english], chinese, english)
        }
        XCTAssertEqual(strings["New Session on"], "新建会话于")
    }
}
