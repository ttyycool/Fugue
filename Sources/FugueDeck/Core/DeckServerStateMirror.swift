import Foundation
import FugueRPCWire

/// An event frame of fugue-server, read without parsing its payload (shared with the Terminal
/// app: `FugueServerEventFrame`).
typealias DeckServerEventFrame = FugueServerEventFrame

/// The last `server.state` of a host, kept up to date from the server's events
/// (`FugueServerStateMirror`, shared with the Terminal app).
///
/// Deck used to take the whole `server.state` again (and decode it, about 3.6 MB of allocations
/// for 40 tabs) after every event and on every periodic refresh. Deck asks only for the whole
/// state (`current()`): anything the mirror cannot apply makes the next refresh take it whole.
typealias DeckServerStateMirror = FugueServerStateMirror<DeckSessionSnapshot>

extension DeckBlockSnapshot: FugueMirroredBlock {}
extension DeckWindowSnapshot: FugueMirroredWindow {}

extension DeckSessionSnapshot: FugueMirroredSession {
    /// `block.meta_changed`'s payload (`BlockMetaPayload`): what a terminal's row shows.
    private struct BlockMeta: Decodable {
        var block_id: String?
        var title: String
        var label: String?
        var program_name: String
        var cwd: String
        var pid: Int32
        var foreground_group: Int32
        var exited: Int?
        var statuses: [String: DeckProgramStatus]?
        var activity: DeckServerActivity?
        var agent: String?
        var agent_title: String?
        var agent_command: DeckBlockAgentCommand?
        var own_account: Bool?
    }

    private struct ActivityChanged: Decodable {
        var block_id: String?
        var window_id: String?
        var activity: DeckServerActivity
        var window_activity: DeckWindowActivity?
    }

    public static func blockMetaChange(_ payload: Data) -> FugueMirrorChange<DeckBlockSnapshot>? {
        guard let meta = try? JSONDecoder().decode(BlockMeta.self, from: payload) else { return nil }
        return FugueMirrorChange(id: meta.block_id) { block in
            block.title = meta.title
            block.label = meta.label
            block.program_name = meta.program_name
            block.cwd = meta.cwd
            block.pid = meta.pid
            block.foreground_group = meta.foreground_group
            block.exited = meta.exited
            block.statuses = meta.statuses ?? [:]
            block.activity = meta.activity
            block.agent = meta.agent
            block.agent_title = meta.agent_title
            block.agent_command = meta.agent_command
            block.own_account = meta.own_account
        }
    }

    public static func activityChange(_ payload: Data) -> FugueMirrorActivityChange<DeckWindowSnapshot>? {
        guard let change = try? JSONDecoder().decode(ActivityChanged.self, from: payload) else { return nil }
        return FugueMirrorActivityChange(blockID: change.block_id, windowID: change.window_id,
                                         block: { $0.activity = change.activity },
                                         window: { $0.activity = change.window_activity })
    }
}
