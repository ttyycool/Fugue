import AppKit
import Foundation

/// fugue-server's `ui.focus` event (feature `ui_focus.v1`): select a terminal or tab in the
/// windows that show it, without raising a window or the app. The server sends it for `ui.focus`
/// requests and when the `fugue` CLI focuses something over its control socket (`fugue focus`,
/// `fugue window focus`, `fugue block focus`), so those commands move the Terminal's UI as they
/// did when the Terminal app served the CLI itself (`LocalControlRouter.focus`).
///
/// Listens on this Mac's server, and again on each new connection to it; another server's
/// events (remote hosts) are ignored. Off when `serverFocusRequestsEnabled` is false.
@MainActor
final class ServerFocusRequests {
    static let shared = ServerFocusRequests()
    static let enabledKey = "serverFocusRequestsEnabled"

    private weak var delegate: AppDelegate?
    private weak var client: FugueServerClient?
    private var handlerToken: UUID?
    private var observer: NSObjectProtocol?
    var defaults: UserDefaults = .standard

    var isEnabled: Bool { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }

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
        guard let newClient, newClient !== client, newClient.remoteHostID == nil else { return }
        if let client, let handlerToken { client.removeEventHandler(handlerToken) }
        client = newClient
        handlerToken = newClient.addEventHandler { event, _ in
            guard event.event == "ui.focus" else { return }
            let (blockID, windowID) = (event.block_id, event.window_id)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard ServerFocusRequests.shared.isEnabled else { return }
                    _ = ServerFocusRequests.shared.focus(blockID: blockID, windowID: windowID)
                }
            }
        }
    }

    /// Selects the tab showing server window `windowID` (and the pane of `blockID`, when given) in
    /// the window that lists its session. False when no window of this Fugue shows it.
    @discardableResult
    func focus(blockID: String?, windowID: String?) -> Bool {
        guard let delegate else { return false }
        let paneID = blockID.flatMap { WorkspaceModel.serverUUID($0, prefix: "block") }
        let tabID = windowID.flatMap { WorkspaceModel.serverUUID($0, prefix: "window") }
        for model in delegate.allLiveModels where !model.isClosed {
            let tab = model.tabs.first { tab in
                if let paneID { return tab.paneIDs.contains(paneID) }
                return tab.id == tabID
            }
            guard let tab else { continue }
            if model.window == nil {
                delegate.hostWindow(for: model)?.setActiveSession(model)
            }
            if model.selectedTab != tab.id { model.selectTab(tab.id) }
            if let paneID, model.panes[paneID].map({ !$0.isClosed }) == true { model.focus(paneID) }
            return true
        }
        return false
    }
}
