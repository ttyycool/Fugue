import AppKit

/// Pane and tab actions that Build 1758 exposes for key bindings and `do`
/// (`client.tab.close_others`, `pane.close_others`, `pane.new_floating`,
/// `pane.rename`) but keeps out of its menus and palette.
extension WorkspaceModel {
    /// Close Other Tabs: closes every tab in this session except the selected one.
    func closeOtherTabs() {
        guard !isClosed, let keep = selectedTab else { return }
        for id in tabs.map(\.id) where id != keep { closeTab(id) }
    }

    /// Close Other Panes: keeps only the focused pane in the current tab.
    func closeOtherPanes() {
        guard !isClosed, let tabID = selectedTab, let keep = focusedPane?.id,
              let tab = tabs.first(where: { $0.id == tabID }) else { return }
        for id in tab.paneIDs where id != keep { closePaneInTab(tabID, pane: id) }
    }

    /// New Floating Pane: starts a terminal in the focused pane's directory and floats it.
    func newFloatingPane() {
        guard !isClosed, let created = split(.right, focus: true) else { return }
        toggleFloating(created.id)
    }

    /// Rename Pane: a palette page like Rename Tab (Build 1853), not a sheet.
    func renamePane(_ id: UUID? = nil) {
        guard !isClosed, !settingsBlocksInput, window?.attachedSheet == nil, NSApp.modalWindow == nil,
              let pane = id.flatMap({ panes[$0] }) ?? focusedPane else { return }
        if paletteSubpage == .renamePane(pane.id) { return }
        window?.makeKeyAndOrderFront(nil)
        openPaletteSubpage(.renamePane(pane.id))
    }
}
