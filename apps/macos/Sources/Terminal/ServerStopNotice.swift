import Foundation

/// fugue-server's `server.stopping` event: this Mac's server is about to end every terminal it
/// runs, whoever stops it (the menu bar helper's Stop or Restart Server, Fugue Agents, another
/// client's `server.shutdown`, SIGTERM at logout). The Terminal saves its sessions at once, while
/// the agents still run, as its own Stop Server does first (`AppDelegate.beginStoppingServer`);
/// later saves keep each pane's agent as that save found it (`panesWhoseServerWentAway`).
///
/// A restart that keeps the terminals (`keep_terminals`, a server whose terminals run in PTY
/// holders) ends nothing: the next server takes them over with the same ids and the windows
/// reattach in place (`ServerComeback`). Nothing is saved for a restore then.
///
/// 2026-12-17: the helper stopped the server 12 s after Fugue had restored its sessions, and
/// Fugue, quit two seconds later, did not know the server was going: its save wrote the agents
/// still starting, or already ending, as plain shells.
///
/// Listens on this Mac's server (`FugueServerRuntime.shared`), and again on each new connection.
@MainActor
final class ServerStopNotice {
    static let shared = ServerStopNotice()

    private weak var delegate: AppDelegate?
    private weak var client: FugueServerClient?
    private var handlerToken: UUID?
    private var observer: NSObjectProtocol?

    /// Starts listening; call once at launch, before the server connects.
    func start(delegate: AppDelegate) {
        self.delegate = delegate
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: FugueServerRuntime.didConnectNotification, object: nil, queue: .main
            ) { [weak self] note in
                let client = note.object as? FugueServerClient
                MainActor.assumeIsolated { self?.attach(to: client ?? FugueServerRuntime.shared) }
            }
        }
        attach(to: FugueServerRuntime.shared)
    }

    private func attach(to newClient: FugueServerClient?) {
        guard let newClient, newClient !== client else { return }
        if let client, let handlerToken { client.removeEventHandler(handlerToken) }
        client = newClient
        handlerToken = newClient.addEventHandler { [weak newClient] event, payload in
            guard event.event == FugueServerClient.serverStoppingEvent, let newClient, newClient.remoteHostID == nil else { return }
            // The terminals go on in the next server: nothing to save for a restore.
            guard ServerStoppingDTO.read(payload)?.keepsTerminals != true else { return }
            MainActor.assumeIsolated { ServerStopNotice.shared.delegate?.localServerIsStopping() }
        }
    }
}

/// `server.stopping`'s payload. A server from before holders sends only `block_count`.
struct ServerStoppingDTO: Decodable, Equatable {
    var block_count: Int?
    var restart: Bool?
    /// The terminals are handed to the next server and keep running (`server.restart
    /// {keep_terminals: true}`).
    var keep_terminals: Bool?
    /// The server starts its own binary again.
    var relaunch: Bool?

    var keepsTerminals: Bool { keep_terminals == true }

    /// The payload of an event frame, or of the whole frame (`{"event": …, "payload": {…}}`).
    static func read(_ data: Data) -> ServerStoppingDTO? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let payload = (object["payload"] as? [String: Any]) ?? object
        return ServerStoppingDTO(block_count: payload["block_count"] as? Int, restart: payload["restart"] as? Bool,
                                 keep_terminals: payload["keep_terminals"] as? Bool, relaunch: payload["relaunch"] as? Bool)
    }
}
