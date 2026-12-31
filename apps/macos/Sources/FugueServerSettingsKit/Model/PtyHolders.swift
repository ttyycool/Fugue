import Foundation

// fugue-server's PTY holders (`pty_holders.v1`, macOS): terminals can share a host process.
// Each block still has its own PTY and child. A restart (`server.restart {keep_terminals: true}`)
// hands the terminals to the next server with the same session, window and block ids; a crash
// leaves them to the next server too (`last_start.source` `checkpoint` or `holders`). A real stop
// (`server.shutdown`, SIGTERM at logout) still ends every terminal.
//
// Everything here is read optionally: a server without holders (an older build, one started with
// `FUGUE_PTY_HOLDERS=0`, Linux and Windows by default) sends none of it, and the apps then behave
// as they did before holders.

/// `server.info`'s `pty_holders`. Decoding never fails: a field of an unexpected type reads as
/// absent, so it can never cost the rest of `server.info`.
public struct ServerPtyHoldersDTO: Codable, Equatable, Sendable {
    /// One terminal's holder.
    public struct Block: Codable, Equatable, Sendable {
        public var block_id: String
        /// Several blocks may name the same host. The block ID identifies a terminal.
        public var holder_pid: Int?
        public var child_pid: Int?
        public var holderProtocol: Int?
        public var version: String?
        public var build: String?
        public var revision: String?
        public var adopted: Bool?
        /// The holder runs older holder code than the server would start now:
        /// `server.restart_holders` can replace it.
        public var outdated: Bool?

        private enum CodingKeys: String, CodingKey {
            case block_id, holder_pid, child_pid, holderProtocol = "protocol", version, build, revision, adopted, outdated
        }

        public init(block_id: String, holder_pid: Int? = nil, child_pid: Int? = nil, holderProtocol: Int? = nil,
                    version: String? = nil, build: String? = nil, revision: String? = nil, adopted: Bool? = nil,
                    outdated: Bool? = nil) {
            self.block_id = block_id
            self.holder_pid = holder_pid
            self.child_pid = child_pid
            self.holderProtocol = holderProtocol
            self.version = version
            self.build = build
            self.revision = revision
            self.adopted = adopted
            self.outdated = outdated
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            block_id = (try? c.decodeIfPresent(String.self, forKey: .block_id)) ?? ""
            holder_pid = try? c.decodeIfPresent(Int.self, forKey: .holder_pid)
            child_pid = try? c.decodeIfPresent(Int.self, forKey: .child_pid)
            holderProtocol = try? c.decodeIfPresent(Int.self, forKey: .holderProtocol)
            version = try? c.decodeIfPresent(String.self, forKey: .version)
            build = try? c.decodeIfPresent(String.self, forKey: .build)
            revision = try? c.decodeIfPresent(String.self, forKey: .revision)
            adopted = try? c.decodeIfPresent(Bool.self, forKey: .adopted)
            outdated = try? c.decodeIfPresent(Bool.self, forKey: .outdated)
        }
    }

    /// How the running server started.
    public struct LastStart: Codable, Equatable, Sendable {
        /// `handoff` (a restart handed the terminals over), `checkpoint` or `holders` (it found
        /// them after a crash), or `fresh` (it started with no terminal of an earlier server).
        public var source: String?
        public var at_ms: Int64?
        public var adopted: Int?
        public var from_snapshot: Int?
        public var replayed: Int?
        public var ended: Int?
        public var dropped: Int?
        public var took_ms: Int64?

        public init(source: String? = nil, at_ms: Int64? = nil, adopted: Int? = nil, from_snapshot: Int? = nil,
                    replayed: Int? = nil, ended: Int? = nil, dropped: Int? = nil, took_ms: Int64? = nil) {
            self.source = source
            self.at_ms = at_ms
            self.adopted = adopted
            self.from_snapshot = from_snapshot
            self.replayed = replayed
            self.ended = ended
            self.dropped = dropped
            self.took_ms = took_ms
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = try? c.decodeIfPresent(String.self, forKey: .source)
            at_ms = try? c.decodeIfPresent(Int64.self, forKey: .at_ms)
            adopted = try? c.decodeIfPresent(Int.self, forKey: .adopted)
            from_snapshot = try? c.decodeIfPresent(Int.self, forKey: .from_snapshot)
            replayed = try? c.decodeIfPresent(Int.self, forKey: .replayed)
            ended = try? c.decodeIfPresent(Int.self, forKey: .ended)
            dropped = try? c.decodeIfPresent(Int.self, forKey: .dropped)
            took_ms = try? c.decodeIfPresent(Int64.self, forKey: .took_ms)
        }

        /// The server took over the terminals of the one before it (a restart's handoff, or the
        /// holders a crash left), rather than starting without any.
        public var tookOverTerminals: Bool {
            guard let source, !source.isEmpty else { return false }
            return source != "fresh"
        }
    }

    public var enabled: Bool?
    public var holderProtocol: Int?
    public var min_protocol: Int?
    public var holder_blocks: Int?
    public var direct_blocks: Int?
    /// No terminal runs outside a holder and holders are on: a restart keeps every terminal.
    public var terminals_survive_restart: Bool?
    public var blocks: [Block]?
    public var last_start: LastStart?

    private enum CodingKeys: String, CodingKey {
        case enabled, holderProtocol = "protocol", min_protocol, holder_blocks, direct_blocks, terminals_survive_restart
        case blocks, last_start
    }

    public init(enabled: Bool? = nil, holderProtocol: Int? = nil, min_protocol: Int? = nil, holder_blocks: Int? = nil,
                direct_blocks: Int? = nil, terminals_survive_restart: Bool? = nil, blocks: [Block]? = nil,
                last_start: LastStart? = nil) {
        self.enabled = enabled
        self.holderProtocol = holderProtocol
        self.min_protocol = min_protocol
        self.holder_blocks = holder_blocks
        self.direct_blocks = direct_blocks
        self.terminals_survive_restart = terminals_survive_restart
        self.blocks = blocks
        self.last_start = last_start
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try? c.decodeIfPresent(Bool.self, forKey: .enabled)
        holderProtocol = try? c.decodeIfPresent(Int.self, forKey: .holderProtocol)
        min_protocol = try? c.decodeIfPresent(Int.self, forKey: .min_protocol)
        holder_blocks = try? c.decodeIfPresent(Int.self, forKey: .holder_blocks)
        direct_blocks = try? c.decodeIfPresent(Int.self, forKey: .direct_blocks)
        terminals_survive_restart = try? c.decodeIfPresent(Bool.self, forKey: .terminals_survive_restart)
        blocks = (try? c.decodeIfPresent([Block].self, forKey: .blocks))?.filter { !$0.block_id.isEmpty }
        last_start = try? c.decodeIfPresent(LastStart.self, forKey: .last_start)
    }

    /// The blocks whose holder is outdated.
    public var outdatedBlocks: [String] { (blocks ?? []).filter { $0.outdated == true }.map(\.block_id) }
}

/// What the apps decide from a server's holders.
public enum ServerHolders {
    /// In `features`: the server knows holders (`server.restart`, `server.info.pty_holders`).
    public static let feature = "pty_holders.v1"
    /// In `features`: holders can be restarted under the server's control (`block.restart_holder`,
    /// `server.restart_holders`, `outdated` per holder).
    public static let restartFeature = "pty_holders.restart.v1"

    /// Whether restarting the server now keeps every terminal running: it knows holders and says
    /// so (holders on, no terminal started directly). False for a server without holders, which
    /// is what keeps every app's behaviour against it as it was.
    public static func terminalsSurviveRestart(features: [String]?, holders: ServerPtyHoldersDTO?) -> Bool {
        features?.contains(feature) == true && holders?.terminals_survive_restart == true
    }

    /// Whether the server answering now runs the terminals of the server a client lost, with the
    /// same ids: it took them over as it started (`last_start.source` other than `fresh`), or it
    /// is that same server (`started_at_ms` unchanged: only the connection dropped). Only a server
    /// with holders is asked; one without them never kept anything.
    public static func keepsTerminals(ofServerStartedAt lostStartedAt: Int64?, features: [String]?,
                                      holders: ServerPtyHoldersDTO?, startedAt: Int64?) -> Bool {
        guard features?.contains(feature) == true else { return false }
        if let lostStartedAt, let startedAt, lostStartedAt == startedAt { return true }
        return holders?.last_start?.tookOverTerminals == true
    }

    /// Whether to hand the outdated holders of the server `info` describes over now: once per
    /// server start (`started_at_ms`), whoever started it, and only when some are outdated.
    /// `handedOverStart` is the start this was last done for.
    public static func handsOverOutdatedHolders(_ info: ServerInfoDTO?, handedOverStart: Int64?) -> Bool {
        guard let info, let start = info.started_at_ms, start != handedOverStart else { return false }
        return !info.outdatedHolderBlocks.isEmpty
    }

    /// The outdated holders to offer a respawn for: those still outdated after their handover was
    /// tried for this server start (they cannot hand over). None before that was tried.
    public static func outdatedAfterHandover(_ info: ServerInfoDTO?, handedOverStart: Int64?) -> [String] {
        guard let info, let start = info.started_at_ms, start == handedOverStart else { return [] }
        return info.outdatedHolderBlocks
    }

    /// How many agents are in the middle of a turn: working, or waiting on the user
    /// (`server.busy_terminals`). A reply nobody has seen is not one: its turn has ended. Nil
    /// when the server could not say (`busy` nil), which is not known to be safe.
    ///
    /// An update nobody asked for waits while any is: terminals survive a restart in their
    /// holders, but whether a turn in flight survives its client reconnecting (a Codex or TRAE
    /// turn through the hosted app-server) is not verified for every agent.
    public static func agentsMidTurn(_ busy: [BusyTerminalDTO]?) -> Int? {
        busy.map { $0.filter { $0.reason != "unseen" }.count }
    }

    /// An exit code a terminal reports as -1: unknown (a program handed from one holder to
    /// another, or adopted after a crash, ends without its holder seeing its status).
    public static let unknownExitCode = -1
}

/// `server.restart_holders`' reply: for each block what was done (`handover`, `respawn`), or why
/// not (`skipped`: up to date, or a holder that cannot hand over, which a handover leaves running
/// as it is and never respawns; `error`: it was tried and failed).
public struct HolderRestartReport: Decodable, Equatable, Sendable {
    public struct Result: Decodable, Equatable, Sendable {
        public var block_id: String
        public var done: String?
        public var skipped: String?
        public var error: String?

        public init(block_id: String, done: String? = nil, skipped: String? = nil, error: String? = nil) {
            self.block_id = block_id
            self.done = done
            self.skipped = skipped
            self.error = error
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            block_id = (try? c.decodeIfPresent(String.self, forKey: .block_id)) ?? ""
            done = try? c.decodeIfPresent(String.self, forKey: .done)
            skipped = try? c.decodeIfPresent(String.self, forKey: .skipped)
            error = try? c.decodeIfPresent(String.self, forKey: .error)
        }

        private enum CodingKeys: String, CodingKey { case block_id, done, skipped, error }
    }

    public var results: [Result]

    public init(results: [Result]) { self.results = results }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = (try? c.decodeIfPresent([Result].self, forKey: .results)) ?? []
    }

    private enum CodingKeys: String, CodingKey { case results }

    public var done: [String] { results.filter { $0.done != nil }.map(\.block_id) }
    public var failed: [String] { results.filter { $0.error != nil }.map(\.block_id) }
    /// Blocks a handover left as they are: their holder cannot hand over (`skipped: "cannot hand
    /// over: …"`), or the handover failed.
    public var notHandedOver: [String] {
        results.filter { $0.error != nil || $0.skipped?.hasPrefix("cannot hand over") == true }.map(\.block_id)
    }
}

extension ServerInfoDTO {
    /// `ServerHolders.terminalsSurviveRestart` for this server.
    public var terminalsSurviveRestart: Bool { ServerHolders.terminalsSurviveRestart(features: features, holders: pty_holders) }

    /// The server can restart holders (`pty_holders.restart.v1`).
    public var canRestartHolders: Bool { features?.contains(ServerHolders.restartFeature) == true }

    /// Blocks whose holder is outdated, on a server that can restart them.
    public var outdatedHolderBlocks: [String] { canRestartHolders ? (pty_holders?.outdatedBlocks ?? []) : [] }
}
