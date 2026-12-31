import AppKit
import Foundation

/// fugue-server's `ui.reveal` event (contract C4): another client, Fugue Agents' "Show in
/// Terminal", asks for a terminal to be brought to the front. Fugue selects the window, tab and
/// pane that show the block and activates itself, as the control socket's `focus` op does.
///
/// Listens on this Mac's server (`FugueServerRuntime.shared`), and again on each new connection
/// to it. A block of a session this Fugue does not list is listed first
/// (`ServerSessionFollower`); another server's block is ignored.
@MainActor
final class ServerRevealRequests {
    static let shared = ServerRevealRequests()

    private weak var delegate: AppDelegate?
    private weak var client: FugueServerClient?
    private var handlerToken: UUID?
    private var observer: NSObjectProtocol?

    /// Starts listening; call once at launch, before the server connects.
    func start(delegate: AppDelegate) {
        self.delegate = delegate
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: FugueServerRuntime.didConnectNotification, object: nil, queue: .main
        ) { [weak self] note in
            let client = note.object as? FugueServerClient
            MainActor.assumeIsolated { self?.attach(to: client ?? FugueServerRuntime.shared) }
        }
        attach(to: FugueServerRuntime.shared)
    }

    private func attach(to newClient: FugueServerClient?) {
        guard let newClient, newClient !== client else { return }
        if let client, let handlerToken { client.removeEventHandler(handlerToken) }
        client = newClient
        handlerToken = newClient.addEventHandler { [weak newClient] event, _ in
            guard event.event == "ui.reveal", let blockID = event.block_id else { return }
            let sessionID = event.session_id
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    _ = ServerRevealRequests.shared.reveal(blockID: blockID, sessionID: sessionID, client: newClient)
                }
            }
        }
    }

    /// Brings the pane showing server block `blockID` to the front. A block of a session this
    /// Fugue does not list yet (made while no window was open) is listed first, in a window of its
    /// own when none is open: the request asks for it to be shown.
    @discardableResult
    func reveal(blockID: String, sessionID: String?, client: FugueServerClient?) -> Bool {
        if reveal(blockID: blockID) { return true }
        guard let sessionID, let client, client.isConnected, client.remoteHostID == nil,
              let dto = try? client.sessionSnapshot(sessionID),
              ServerSessionFollower.shared.adopt(dto, client: client, openWindow: true) != nil else { return false }
        return reveal(blockID: blockID)
    }

    /// Brings the pane showing server block `blockID` to the front. False when no window of this
    /// Fugue shows it.
    @discardableResult
    func reveal(blockID: String) -> Bool {
        guard let delegate, let paneID = WorkspaceModel.serverUUID(blockID, prefix: "block"),
              let model = delegate.allLiveModels.first(where: { !$0.isClosed && $0.panes[paneID].map { !$0.isClosed } == true }),
              let tab = model.tabs.first(where: { $0.paneIDs.contains(paneID) }) else { return false }
        if model.window == nil {
            delegate.hostWindow(for: model)?.setActiveSession(model)
        }
        if model.selectedTab != tab.id { model.selectTab(tab.id) }
        model.focus(paneID)
        if NSApp.activationPolicy() != .prohibited, let window = model.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }
}
