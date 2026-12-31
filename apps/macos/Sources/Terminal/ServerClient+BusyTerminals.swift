import Foundation

/// A terminal that stopping the server would interrupt (`server.busy_terminals`).
struct ServerBusyTerminalDTO: Decodable, Equatable, Sendable {
    let block_id: String
    let name: String
    /// `working`, `blocked` or `unseen`.
    let reason: String
    let agent: String?
}

private struct ServerBusyTerminalsReplyDTO: Decodable {
    let terminals: [ServerBusyTerminalDTO]
}

/// A server with it says what stopping it would end (`server.busy_terminals`).
let serverBusyTerminalsFeature = "busy_terminals.v1"

extension FugueServerClient {
    /// What stopping or restarting this server would end; nil from a server without
    /// `server.busy_terminals` (or one that does not answer in time).
    func busyTerminals(timeout: TimeInterval = 1.5) -> [ServerBusyTerminalDTO]? {
        (try? callDecodable(ServerBusyTerminalsReplyDTO.self, method: "server.busy_terminals", timeout: timeout))?.terminals
    }
}
