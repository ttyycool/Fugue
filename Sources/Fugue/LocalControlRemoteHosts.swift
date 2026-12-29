import AppKit
import Foundation
import FugueControlProtocol

/// The saved remote hosts the control socket's `session.create {host_id}` makes sessions on:
/// `RemoteHostManager` in the app, a stand-in in tests. (Fugue Agents no longer asks the app about
/// remote hosts: it reads this Mac's fugue-server's list, `remote_hosts.*`, and connects to each
/// host itself, so the `remote_host.*` and `deck.snapshot` methods it used are gone.)
@MainActor
protocol LocalControlRemoteHosts: AnyObject {
    /// Every saved host in the sidebar's order, with its connection state.
    var controlHostStates: [(record: RemoteHostRecord, state: RemoteHostConnectionState)] { get }
    func createSessionOrReconnect(on hostID: UUID, label: String?, cwd: String?)
    /// Makes a session on a connected host; `completion` gets its id once Fugue has it in a
    /// window. False, doing nothing, when the host is not connected.
    func createSession(
        on hostID: UUID, label: String?, cwd: String?, select: Bool,
        completion: (@MainActor (Result<UUID, Error>) -> Void)?
    ) -> Bool
}

extension RemoteHostManager: LocalControlRemoteHosts {
    var controlHostStates: [(record: RemoteHostRecord, state: RemoteHostConnectionState)] {
        hosts.map { ($0, state(for: $0.id)) }
    }
}

extension RemoteHostConnectionState {
    /// `connected`, `connecting`, `reconnecting` or `disconnected`.
    var controlName: String {
        switch self {
        case .connected: return "connected"
        case .connecting: return "connecting"
        case .reconnecting: return "reconnecting"
        case .disconnected: return "disconnected"
        }
    }
}
