import Foundation
import FugueRPCWire

/// The Terminal app keeps its server's state from the server's events (`FugueServerStateMirror`,
/// shared with Fugue Agents), so a session's windows refresh from it instead of taking
/// `session.view` again after every change.
///
/// What the events carry is applied: titles, labels, programs, statuses, activity, agents,
/// tab labels and mutes, session labels, focus. A session whose tabs, terminals or layout an event
/// changed (`window.created`, `block.closed`, `window.layout_changed`, …) is taken again with
/// `session.view`; a missed event, an event the mirror does not know, or a server without an
/// event counter drops everything kept; nothing kept longer than `maxAge` is used. Callers acting
/// on their own (launch, connecting a host, anything right after this app changed something,
/// where the server's reply can come before its event) take the state themselves
/// (`fetchState`, `sessionSnapshot(whole: true)`).
extension FugueServerClient {
    /// Session `id` as the server lists it: the kept one when it can stand for the server's
    /// (`whole: false`, for a refresh that follows the server's events), else `session.view`.
    func sessionSnapshot(_ id: String, whole: Bool = false) throws -> ServerSessionSnapshotDTO {
        if !whole, let kept = stateMirrorLock.withLock({ stateMirror.session(id) }) { return kept }
        stateMirrorLock.withLock { stateMirror.beginSessionFetch(id) }
        let fetched: ServerSessionSnapshotDTO
        do {
            fetched = try callDecodable(ServerSessionSnapshotDTO.self, method: "session.view", params: ["session_id": id])
        } catch {
            stateMirrorLock.withLock { _ = stateMirror.finishSessionFetch(id, nil) }
            throw error
        }
        return stateMirrorLock.withLock { stateMirror.finishSessionFetch(id, fetched) } ?? fetched
    }

    /// The kept state, when it can stand for the server's whole state (tests).
    var keptState: [ServerSessionSnapshotDTO]? { stateMirrorLock.withLock { stateMirror.current() } }

    /// How many times the whole state and one session were taken (tests).
    var stateFetchCounts: (whole: Int, sessions: Int) {
        stateMirrorLock.withLock { (stateMirror.fullFetches, stateMirror.sessionFetches) }
    }
}
