import AppKit
import FugueServerSettingsKit
import SwiftUI

/// Presents Add Remote Host / Edit Remote Host from wherever the app offers it (Settings › Remote
/// Hosts, the command palette, the sidebar's and a workspace's menus, a pairing link): the shared
/// settings' dialog (`ServerSettingsHostEditor`, FugueServerSettingsKit) in a panel of its own, a
/// sheet of the window it was asked from. The Terminal's hosting makes the dialog save through
/// `RemoteHostManager` (`TerminalServerSettingsHosting`), so it works the same in a launch
/// without a server, where the hosts are kept in this app's preferences.
@MainActor
final class AddRemoteHostWindowController {
    static let shared = AddRemoteHostWindowController()
    private(set) var panel: NSPanel?
    /// Tests: takes the panel in place of showing it (as a sheet of the window, or centred).
    var show: ((NSPanel, NSWindow?) -> Void)?

    /// The dialog's settings: the app's one store and the Terminal's hosting.
    private func editorContext() -> (store: ServerSettingsStore, hosting: ServerSettingsHosting) {
        (TerminalServerSettings.shared.sharedStore(), TerminalServerSettingsHosting.hosting(feishu: nil))
    }

    func present(
        over parentWindow: NSWindow? = nil,
        initialAddress: String = "",
        initialLabel: String = "",
        routes: [(title: String, address: String)] = [],
        authRequiredHint: Bool? = nil
    ) {
        let (store, hosting) = editorContext()
        present(.add(store: store, hosting: hosting, name: initialLabel, address: initialAddress,
                     routes: routes, authRequired: authRequiredHint),
                over: parentWindow)
    }

    func presentEdit(host: RemoteHostRecord, over parentWindow: NSWindow? = nil) {
        let (store, hosting) = editorContext()
        present(.edit(store: store, hosting: hosting, id: host.id.uuidString, name: host.displayName, address: host.address, token: host.token),
                over: parentWindow)
    }

    func presentEdit(hostID: UUID, over parentWindow: NSWindow? = nil) {
        guard let host = RemoteHostManager.shared.host(withID: hostID) else { return }
        presentEdit(host: host, over: parentWindow)
    }

    /// `editor` in its panel. An empty Add Remote Host asked for while a dialog is open brings
    /// that dialog forward instead of replacing it.
    func present(_ editor: ServerSettingsHostEditor, over parentWindow: NSWindow? = nil) {
        TerminalServerSettings.followLanguage()
        let parentWindow = parentWindow ?? NSApp.keyWindow
        if let existing = panel {
            if editor.isBlank {
                if show == nil { existing.makeKeyAndOrderFront(nil) }
                return
            }
            dismiss()
        }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        p.title = editor.title
        p.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: editor.view(done: { [weak self] in self?.dismiss() }))
        p.contentView = host
        p.setContentSize(host.fittingSize)
        panel = p
        if let show {
            show(p, parentWindow)
        } else if let parentWindow {
            parentWindow.beginSheet(p) { [weak self] _ in
                self?.panel = nil
            }
        } else {
            p.center()
            p.makeKeyAndOrderFront(nil)
        }
    }

    func dismiss() {
        guard let p = panel else { return }
        if let parent = p.sheetParent {
            parent.endSheet(p)
        } else {
            p.close()
        }
        panel = nil
    }
}
