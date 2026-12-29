import AppKit
import Foundation

/// The sessions of this Mac's fugue-server as they come and go while Fugue runs. Fugue took them
/// only at launch (`reattachLiveServerSessions`), so a session made by another client (Fugue
/// Deck's New Session, `fugue session new`, an agent or a Feishu schedule through the server) did
/// not appear until Fugue was opened again, and Deck's "Show in Terminal" did nothing for it.
///
/// - `session.created`: a session no window shows is listed in the window that shows this
///   server's sessions, after the last of them (the server lists a new session last). It is not
///   selected and no window comes forward. Fugue's own sessions are not doubled: Fugue makes them
///   on the main queue and lists them before the event, delivered on the main queue too, is read.
/// - `session.closed`: a session another client closed leaves its window as a session closed here
///   would (another one takes its place, or the window closes with its last one; Fugue keeps
///   running then). One Fugue closed itself is already gone.
/// - `session.reordered`: each window lists this server's sessions in the server's order.
///
/// Tabs and terminals opened or closed in a listed session follow from each session's own events
/// (`attachToServerSession`). Only this Mac's server is followed; remote hosts have their own
/// (`RemoteHostManager`). A build running local terminals without a server follows nothing.
@MainActor
final class ServerSessionFollower {
    static let shared = ServerSessionFollower()

    private weak var delegate: AppDelegate?
    private weak var client: FugueServerClient?
    private var handlerToken: UUID?
    private var observer: NSObjectProtocol?

    /// Starts following; call once at launch, before the server connects.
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
        // Handlers run on the main queue.
        handlerToken = newClient.addEventHandler { [weak newClient] event, _ in
            guard let newClient else { return }
            MainActor.assumeIsolated { ServerSessionFollower.shared.receive(event, from: newClient) }
        }
    }

    func receive(_ event: ServerEventDTO, from client: FugueServerClient) {
        guard client === self.client else { return }
        let payload = event.payload
        switch event.event {
        case "session.created":
            guard let dto = try? JSONDecoder().decode(ServerSessionSnapshotDTO.self, from: payload) else { return }
            adopt(dto, client: client)
        case "session.closed":
            guard let sessionID = event.session_id else { return }
            sessionClosedElsewhere(sessionID, client: client)
        case "session.reordered":
            guard let order = Self.sessionIDs(payload) else { return }
            followOrder(order, client: client)
        default:
            break
        }
    }

    // MARK: - Sessions made elsewhere

    /// The live model showing server session `sessionID` of `client`, if any.
    private func model(showing sessionID: String, client: FugueServerClient) -> WorkspaceModel? {
        guard let delegate else { return nil }
        let uuid = WorkspaceModel.serverUUID(sessionID, prefix: "session")
        return delegate.allLiveModels.first {
            !$0.isClosed && ($0.serverClient === client && $0.serverSessionID == sessionID || $0.controlID == uuid)
        }
    }

    /// The window listing this server's sessions: the key window when it lists one, else the first
    /// that does, else the key or first window. Nil without a window.
    private func hostWindow(for client: FugueServerClient) -> WorkspaceWindow? {
        guard let delegate else { return nil }
        let open = delegate.windows.filter { !$0.model.isClosed }
        func listsThisServer(_ window: WorkspaceWindow) -> Bool {
            window.model.sessionStore.sessions.contains { !$0.isClosed && $0.serverClient === client }
        }
        let key = open.first { $0.isKeyWindow }
        if let key, listsThisServer(key) { return key }
        return open.first(where: listsThisServer) ?? key ?? open.first
    }

    /// Every live model showing server session `sessionID` of `client`: one per window that lists
    /// it, so two for a session of mirror windows.
    private func models(showing sessionID: String, client: FugueServerClient) -> [WorkspaceModel] {
        guard let delegate else { return [] }
        let uuid = WorkspaceModel.serverUUID(sessionID, prefix: "session")
        return delegate.allWindowModels.filter {
            $0.serverClient === client && $0.serverSessionID == sessionID || $0.controlID == uuid
        }
    }

    /// Lists session `dto` in the window showing this server's sessions, unless a window shows it
    /// already, and in the windows mirroring that one. Returns its model; nil without a window to
    /// list it in (`openWindow` makes one).
    @discardableResult
    func adopt(_ dto: ServerSessionSnapshotDTO, client: FugueServerClient, openWindow: Bool = false) -> WorkspaceModel? {
        guard let delegate, !delegate.terminationPending else { return nil }
        if let shown = model(showing: dto.session_id, client: client) {
            delegate.listInMirrors(shown)
            return shown
        }
        guard let window = hostWindow(for: client) else {
            guard openWindow else { return nil }
            let model = delegate.makeServerModel(dto, client: client, store: WorkspaceSessionStore())
            let window = WorkspaceWindow(model: model)
            delegate.register(window)
            return model
        }
        let store = window.model.sessionStore
        let lastOfServer = store.sessions.lastIndex { !$0.isClosed && $0.serverClient === client }
        let model = delegate.makeServerModel(dto, client: client, store: store, at: lastOfServer.map { $0 + 1 })
        delegate.configureModel(model)
        delegate.listInMirrors(model)
        return model
    }

    /// A remote host's server closed session `sessionID` (`session.closed`): it leaves the window
    /// the same way as one of this Mac's server, its terminals detached, nothing sent back.
    func remoteSessionClosed(_ sessionID: String, client: FugueServerClient) {
        sessionClosedElsewhere(sessionID, client: client)
    }

    /// Each window listing the session lets it go: mirror windows list it once each.
    private func sessionClosedElsewhere(_ sessionID: String, client: FugueServerClient) {
        guard let delegate, !delegate.terminationPending else { return }
        for model in models(showing: sessionID, client: client) where model.serverClient === client && !model.isClosed {
            let window = model.window as? WorkspaceWindow
            let closesWindow = window != nil && !model.sessionStore.sessions.contains {
                $0 !== model && !$0.isClosed && $0.window == nil
            }
            if closesWindow, !delegate.windows.contains(where: { $0 !== window && !$0.model.isClosed }) {
                // Another client closing a session does not quit Fugue.
                delegate.keepRunningAfterServerClosedLastWindow()
            }
            model.closeSession(model.controlID, endingServerSession: false)
        }
    }

    private func followOrder(_ order: [String], client: FugueServerClient) {
        guard let delegate else { return }
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var seenStores: [ObjectIdentifier] = []
        for window in delegate.windows where !window.model.isClosed {
            let store = window.model.sessionStore
            guard !seenStores.contains(ObjectIdentifier(store)) else { continue }
            seenStores.append(ObjectIdentifier(store))
            let listed = store.sessions.filter { !$0.isClosed && $0.serverClient === client }
            let sorted = listed.enumerated().sorted { a, b in
                let ra = rank[a.element.serverSessionID] ?? Int.max
                let rb = rank[b.element.serverSessionID] ?? Int.max
                return ra != rb ? ra < rb : a.offset < b.offset
            }.map(\.element.controlID)
            if store.reorder(sorted, tellingServers: false) {
                window.model.sessionOrderChangedElsewhere()
            }
        }
    }

    /// `session.reordered`'s `session_ids`.
    static func sessionIDs(_ payload: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        return object["session_ids"] as? [String]
    }
}
