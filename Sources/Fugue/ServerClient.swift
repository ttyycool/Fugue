import Darwin
import Foundation
import FugueControlProtocol
import FugueRPCWire
import FugueServerSettingsKit

/// Wire protocol v1 frame kinds matching `fugue-protocol` in Rust.
enum FugueFrameKind: UInt8 {
    case rpcRequest = 0x01
    case ptyInput = 0x02
    case ptyResize = 0x03
    case subscribeBlock = 0x04
    case unsubscribeBlock = 0x05
    case ping = 0x06

    case rpcResponse = 0x81
    case event = 0x82
    case snapshotBegin = 0x83
    case snapshotChunk = 0x84
    case snapshotReady = 0x85
    case ptyOutput = 0x86
    case blockMeta = 0x87
    case pong = 0x88
}

struct FugueWireFrame {
    static let protocolVersion: UInt8 = 1
    static let headerLength = 12
    static let maxPayloadLength = 32 * 1024 * 1024

    var kind: FugueFrameKind
    var flags: UInt16 = 0
    var streamID: UInt32 = 0
    var payload: Data

    func encode() -> Data {
        var out = Data(capacity: Self.headerLength + payload.count)
        out.append(Self.protocolVersion)
        out.append(kind.rawValue)
        var f = flags.littleEndian
        var s = streamID.littleEndian
        var l = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &f) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &l) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

// MARK: - Server State DTOs (mirroring fugue-protocol::model)

struct ServerProgramStatusDTO: Codable, Equatable, Sendable {
    var id: String
    var state: Int
    var kind: Int
    var progress: Int
    var app: String
    var message: String
    var title: String
    var updated_at_ms: Int64
    /// Some client has shown the report (fugue-server keeps "seen" for every client); nil from a
    /// server that predates it.
    var seen: Bool? = nil
}

struct ServerBlockSnapshotDTO: Codable, Equatable, Sendable {
    var block_id: String
    var window_id: String
    var session_id: String
    var title: String
    var label: String?
    var program_name: String
    var cwd: String
    var cols: UInt16
    var rows: UInt16
    var cell_width: UInt32
    var cell_height: UInt32
    var pid: Int32
    var foreground_group: Int32
    var starting: Bool
    var exited: Int?
    var output_seq: UInt64
    var statuses: [String: ServerProgramStatusDTO]
    /// The block's activity as the server resolves it (`activity.v1`); nil from an older server.
    var activity: ServerBlockActivityDTO? = nil
    /// The block's agent (`claude`, `codex`, …) and conversation title as fugue-server resolves
    /// them (`agent_meta.v1`); nil from an older server, or for no agent / no known title.
    var agent: String? = nil
    var agent_title: String? = nil
    /// The registered command the block's agent runs on, or was to run on (`agent_commands.v1`).
    var agent_command: ServerAgentCommandDTO? = nil

    var uuid: UUID {
        let raw = block_id.hasPrefix("block:") ? String(block_id.dropFirst("block:".count)) : block_id
        return UUID(uuidString: raw) ?? UUID()
    }
}

indirect enum ServerLayoutNodeDTO: Codable, Equatable, Sendable {
    case terminal(blockID: String)
    case split(splitID: String, axis: String, ratio: Double, first: ServerLayoutNodeDTO, second: ServerLayoutNodeDTO)

    private enum CodingKeys: String, CodingKey {
        case type, block_id, split_id, axis, ratio, first, second
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        if type == "split" {
            self = .split(
                splitID: try c.decode(String.self, forKey: .split_id),
                axis: try c.decode(String.self, forKey: .axis),
                ratio: try c.decode(Double.self, forKey: .ratio),
                first: try c.decode(ServerLayoutNodeDTO.self, forKey: .first),
                second: try c.decode(ServerLayoutNodeDTO.self, forKey: .second)
            )
        } else {
            self = .terminal(blockID: try c.decode(String.self, forKey: .block_id))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .terminal(let blockID):
            try c.encode("terminal", forKey: .type)
            try c.encode(blockID, forKey: .block_id)
        case .split(let splitID, let axis, let ratio, let first, let second):
            try c.encode("split", forKey: .type)
            try c.encode(splitID, forKey: .split_id)
            try c.encode(axis, forKey: .axis)
            try c.encode(ratio, forKey: .ratio)
            try c.encode(first, forKey: .first)
            try c.encode(second, forKey: .second)
        }
    }
}

struct ServerFloatingLayerDTO: Codable, Equatable, Sendable {
    var layer_id: String
    var layout: ServerLayoutNodeDTO
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var minimized: Bool
    /// Where the layer's panes were tiled before they floated (Dock puts them back); nil from
    /// servers before `floating.v1`.
    var anchors: [ServerDockAnchorDTO]? = nil
}

/// fugue-server's `DockAnchor` (the app's `PaneDockAnchor` with server ids).
struct ServerDockAnchorDTO: Codable, Equatable, Sendable {
    var block_id: String
    var split_id: String
    var axis: String
    var ratio: Double
    var before: Bool
    var siblings: [String]
}

struct ServerWindowSnapshotDTO: Codable, Equatable, Sendable {
    var window_id: String
    var session_id: String
    var label: String
    var focused_block_id: String
    var layout: ServerLayoutNodeDTO
    var floating: [ServerFloatingLayerDTO]
    var zoomed_block_id: String?
    var blocks: [ServerBlockSnapshotDTO]
    /// The rollup of the blocks' activity (`activity.v1`); nil from an older server.
    var activity: ServerWindowActivityDTO? = nil
    /// The window's mute, kept by fugue-server (`agent_meta.v1`); nil from an older server.
    var muted: Bool? = nil
    /// Its panes, most recently focused first by any client (`focus_order.v1`); nil from an
    /// older server (and while the server has no focus noted).
    var recent_focus: [String]? = nil

    var uuid: UUID {
        let raw = window_id.hasPrefix("window:") ? String(window_id.dropFirst("window:".count)) : window_id
        return UUID(uuidString: raw) ?? UUID()
    }
}

struct ServerSessionSnapshotDTO: Codable, Equatable, Sendable {
    var session_id: String
    var label: String
    var cwd: String
    var active_window_id: String?
    var revision: UInt64
    var windows: [ServerWindowSnapshotDTO]

    var uuid: UUID {
        let raw = session_id.hasPrefix("session:") ? String(session_id.dropFirst("session:".count)) : session_id
        return UUID(uuidString: raw) ?? UUID()
    }
}

struct ServerStateSnapshotDTO: Codable, Equatable, Sendable {
    var protocolVersion: UInt32
    var server_pid: UInt32
    var version: String
    var sessions: [ServerSessionSnapshotDTO]

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case server_pid, version, sessions
    }
}

struct ServerInfoDTO: Codable, Equatable, Sendable {
    var protocolVersion: UInt32
    var server_pid: UInt32
    var version: String
    var uptime_seconds: Int64
    var state_dir: String
    var home_dir: String? = nil
    var canonical_home_dir: String? = nil
    var server_socket: String?
    var control_socket: String?
    var http_base_url: String?
    var mobile_url: String?
    var session_count: Int
    var window_count: Int
    var block_count: Int
    var feishu_enabled: Bool
    var feishu_state: String
    var feishu_bot_name: String?
    var feishu_bindings: Int
    var relay_state: String? = nil
    var relay_url: String? = nil
    /// Where a phone opens the mobile page (servers from 2026-12 on); `mobile_url` is this Mac's
    /// own loopback address. See `MobilePairing`.
    var mobile_pairing: ServerMobilePairingDTO? = nil
    /// Capabilities beyond protocol 1 (`activity.v1`, …); nil from a server that predates them.
    var features: [String]? = nil
    /// What build the running server is (`build_identity.v1`, see `ServerBuildIdentity`).
    var build: String? = nil
    var revision: String? = nil
    var executable: String? = nil
    /// When this server started (`pty_holders.v1`): another server, or one restarted in place,
    /// has another.
    var started_at_ms: Int64? = nil
    /// Its PTY holders (`pty_holders.v1`, `ServerPtyHoldersDTO`); nil from a server without them.
    var pty_holders: ServerPtyHoldersDTO? = nil

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case server_pid, version, uptime_seconds, state_dir, home_dir, canonical_home_dir, server_socket, control_socket
        case http_base_url, mobile_url, session_count, window_count, block_count
        case feishu_enabled, feishu_state, feishu_bot_name, feishu_bindings
        case relay_state, relay_url, mobile_pairing, features
        case build, revision, executable
        case started_at_ms, pty_holders
    }

    /// Restarting this server now keeps every terminal running (`ServerHolders`): false for a
    /// server without holders, so everything against it stays as before.
    var terminalsSurviveRestart: Bool { ServerHolders.terminalsSurviveRestart(features: features, holders: pty_holders) }
}

/// `server.info`'s `mobile_pairing`: the mobile page's address for another device (`via` is
/// `relay` or `lan`), or `via: none` and the `reason` there is none.
struct ServerMobilePairingDTO: Codable, Equatable, Sendable {
    var url: String?
    var via: String
    var reason: String?
    var relay_state: String?
}

struct ServerBlockMetaDTO: Codable, Equatable, Sendable {
    var block_id: String
    var title: String
    var label: String?
    var program_name: String
    var cwd: String
    var pid: Int32
    var foreground_group: Int32
    var exited: Int?
    var statuses: [String: ServerProgramStatusDTO]
    /// Present only on the frame `fugue-server` sends every subscriber when a client resizes the
    /// PTY, ordered with the output (older servers never send it).
    var pty_size: ServerPtySizeDTO? = nil
    /// The block's activity (`activity.v1`); nil from an older server.
    var activity: ServerBlockActivityDTO? = nil
    /// `agent_meta.v1`, as in `ServerBlockSnapshotDTO`.
    var agent: String? = nil
    var agent_title: String? = nil
    var agent_command: ServerAgentCommandDTO? = nil
}

struct ServerPtySizeDTO: Codable, Equatable, Sendable {
    var cols: UInt16
    var rows: UInt16
    var cell_width: UInt32
    var cell_height: UInt32
}

struct ServerEventDTO: Codable, Sendable {
    var seq: UInt64
    var event: String
    var session_id: String?
    var window_id: String?
    var block_id: String?
    /// The event's `payload` as the server sent it (`{}` when it sent none): the subscribers that
    /// use it decode it themselves. Not part of the coded form.
    var payload = Data("{}".utf8)

    private enum CodingKeys: String, CodingKey { case seq, event, session_id, window_id, block_id }

    init(seq: UInt64, event: String, session_id: String? = nil, window_id: String? = nil, block_id: String? = nil,
         payload: Data = Data("{}".utf8)) {
        self.seq = seq
        self.event = event
        self.session_id = session_id
        self.window_id = window_id
        self.block_id = block_id
        self.payload = payload
    }

    /// The event of a frame read by `FugueServerEventFrame`; nil for a frame `JSONDecoder` did not
    /// take as one (no `seq`, an id that is neither a string nor null).
    init?(frame: FugueServerEventFrame) {
        guard let seq = frame.seq, !frame.hasMalformedID else { return nil }
        self.init(seq: seq, event: frame.name, session_id: frame.sessionID, window_id: frame.windowID,
                  block_id: frame.blockID, payload: frame.payload)
    }
}

// MARK: - Feishu Server DTOs

struct ServerFeishuCollaboratorDTO: Codable, Equatable, Sendable {
    var id: String
    var open_id: String
    var display_name: String
    var scope: String
    var enabled: Bool
}

struct ServerFeishuConfigDTO: Codable, Equatable, Sendable {
    var enabled: Bool
    var domain: String
    var app_id: String
    var app_secret: String
    var receive_id: String
    var receive_id_type: String
    var owner_open_id: String
    var web_terminal_enabled: Bool
    var web_terminal_port: UInt16
    var web_terminal_relay_enabled: Bool
    var web_terminal_relay_host: String
    var web_terminal_relay_port: UInt16
    var show_thinking: Bool
    var show_tools: Bool
    var notify_on_turn_complete: Bool
    var collaborators: [ServerFeishuCollaboratorDTO]
    /// The language of the bridge's cards and messages (`zh-Hans`, `en`); servers before
    /// `feishu_schedules.v1` ignore it.
    var language: String? = nil
    /// The scheduler's settings (`feishu_schedules.v1`).
    var schedule: ServerFeishuScheduleSettingsDTO? = nil
    /// The bridge preferences the server's bridge acts on (`feishu_launcher.v1`).
    var bridge: ServerFeishuBridgeSettingsDTO? = nil
}

struct ServerFeishuBindingDTO: Codable, Equatable, Sendable {
    var binding_id: String
    var block_id: String
    var session_id: String
    var chat_id: String
    var root_message_id: String
    var card_message_id: String?
    var title: String
    var active: Bool
}

/// `server-config.json`, the server's one configuration: its HTTP port (remote hosts, the mobile
/// page and the web terminal share it), LAN access, its token and the relay it tunnels out to.
struct ServerConfigDTO: Codable, Equatable, Sendable {
    var http_port: Int
    var allow_lan: Bool
    var auth_token: String
    var relay_enabled: Bool
    var relay_url: String
    var relay_auth_token: String?
    var tunnel_id: String
    var node_name: String
}

struct ServerConfigReplyDTO: Decodable, Sendable {
    struct Relay: Decodable, Equatable, Sendable {
        var state: String
        var public_url: String?
        var tunnel_id: String? = nil
        /// Why the tunnel last failed to come up (a refused token, an unreachable host); nil once
        /// it is registered, and from servers that predate it.
        var error: String? = nil
    }
    var config: ServerConfigDTO
    /// The configuration in force: `config` with this run's command-line overrides on top.
    var effective: ServerConfigDTO? = nil
    /// Settings this run took from the command line; changing them in the file has no effect yet.
    var overridden: [String]?
    var relay: Relay?
    /// The address another machine or a phone reaches this server at (with its token), or why
    /// there is none.
    var mobile_pairing: ServerMobilePairingDTO? = nil
}

/// fugue-server's permanent Web Shell (`webshell.status`, `webshell.set_enabled`,
/// `webshell.rotate`, `webshell.adopt_token`): the server serves the `/w?token=…` link through its
/// own relay tunnel, so it works while the app is closed.
struct ServerWebShellStatusDTO: Codable, Equatable, Sendable {
    var enabled: Bool
    var has_token: Bool
    /// The permanent link with its token; nil while Web Shell is off.
    var url: String?
    /// The same link without the token.
    var display_url: String?
    /// `relay`, `lan`, `loopback` or `none`: where `url` points.
    var via: String?
    /// The server's relay tunnel: `connected`, `connecting`, `reconnecting…`, `disconnected`, or
    /// `off` when no relay is configured.
    var relay_state: String
    var relay_public_url: String?
    var active_sessions: Int
    /// `webshell.adopt_token` only: whether the server took the app's token.
    var adopted: Bool? = nil
}

struct ServerFeishuStatusDTO: Codable, Equatable, Sendable {
    var enabled: Bool
    var connection_state: String
    var bot_name: String?
    var bot_open_id: String?
    var web_terminal_url: String?
    var relay_state: String
    var relay_tunnel_id: String?
    var active_bindings: [ServerFeishuBindingDTO]
    var last_error: String?
    /// How many message ids of this app's topics the server routes (`feishu.set_topic_routes`);
    /// nil from a server too old to route them.
    var topic_route_count: Int? = nil
    /// Whether an app takes the server's inbound Feishu events (`feishu.subscribe_inbound`); nil
    /// from a server too old to pass them on.
    var app_inbound_connected: Bool? = nil
    /// Inbound events an app took, and events the server handled itself, since it started.
    var inbound_forwarded: UInt64? = nil
    var inbound_server_handled: UInt64? = nil
    /// Moves whenever the server's scheduled tasks or runs change (`feishu_schedules.v1`).
    var schedule_revision: UInt64? = nil
    /// Terminals the server streams to Feishu itself (its own topics, its scheduled runs): the
    /// app never starts a topic of its own for them.
    var server_owned_blocks: [String]? = nil
    /// Moves when the server's collaborator grants change (`feishu_grants.v1`).
    var grants_revision: UInt64? = nil
    /// The flat groups the server binds to one terminal each (`feishu_groups.v1`).
    var group_bindings: [ServerFeishuGroupBindingDTO]? = nil
    /// The owner and target as the server has them; adopted when `pairing_revision` moves.
    var owner_open_id: String? = nil
    var receive_id: String? = nil
    var receive_id_type: String? = nil
    var pairing_revision: UInt64? = nil
    /// Moves when the server's hosted user OAuth tokens change (`feishu_oauth.v1`).
    var user_oauth_revision: UInt64? = nil
}

/// A Feishu event fugue-server passed to this app (`feishu.inbound`): it holds the only Feishu
/// connection, and the app handles what it receives while connected. The app claims it
/// (`feishu.inbound_claim`) before handling it; a card action is answered with
/// `feishu.inbound_result`.
struct ServerFeishuInboundEvent: Equatable, Sendable {
    var id: String
    /// `message` or `card_action`.
    var kind: String
    /// The event as Feishu delivered it (the same JSON the app's own connection receives).
    var payload: Data

    var isCardAction: Bool { kind == "card_action" }

    /// The event in an `event` frame, or nil for any other event.
    static func decode(eventFrame payload: Data) -> ServerFeishuInboundEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object["event"] as? String == "feishu.inbound",
              let id = object["id"] as? String, !id.isEmpty,
              let event = object["payload"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: event) else { return nil }
        return ServerFeishuInboundEvent(id: id, kind: object["kind"] as? String ?? "message", payload: data)
    }
}

/// One terminal this app streams into a Feishu topic, and every message id of that topic a
/// reply may point at. fugue-server owns the Feishu connection: it types a reply in the topic
/// into `block_id`.
struct ServerFeishuTopicRouteDTO: Codable, Equatable, Sendable {
    var block_id: String
    var message_ids: [String]
}

struct ServerFeishuWebLinkDTO: Codable, Equatable, Sendable {
    var url: String
    var block_id: String
    var writable: Bool
    var expires_at_unix: Int64
}

// MARK: - Client Runtime

enum FugueServerError: LocalizedError {
    case notConnected
    /// The connection was not made, or ended, for a reason known.
    case unreachable(HostConnectFailure)
    case serverBinaryNotFound
    case launchFailed(String)
    case rpcTimeout(String)
    case rpcFailure(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConnected: return L("Not connected to fugue-server")
        case .unreachable(let failure): return L(failure.text)
        case .serverBinaryNotFound: return L("fugue-server binary was not found")
        case .launchFailed(let msg): return L(format: "Failed to launch fugue-server: %@", L(msg))
        case .rpcTimeout(let method): return L(format: "fugue-server RPC timed out: %@", method)
        case .rpcFailure(let msg): return msg
        case .invalidResponse: return L("Invalid response from fugue-server")
        }
    }
}

final class FugueServerClient: @unchecked Sendable {
    struct BlockSubscriptionHandlers {
        var onSnapshot: (Data, UInt64, UInt16, UInt16) -> Void
        var onOutput: (UInt64, Data) -> Void
        var onMeta: (ServerBlockMetaDTO) -> Void
    }

    private struct StreamAssembly {
        var blockID: String
        var handlers: BlockSubscriptionHandlers
        var snapshotBuffer = Data()
        var snapshotSeq: UInt64 = 0
        var snapshotCols: UInt16 = 80
        var snapshotRows: UInt16 = 24
        var snapshotReady = false
        var bufferedOutput: [(UInt64, Data)] = []
    }

    private final class PendingRPC {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error>?
    }

    let stateDirectory: URL
    let socketPath: String
    let controlSocketPath: String

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32 = -1
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    /// Why this connection failed, for the calls that find it gone (guarded by `lock`).
    private var connectFailure: HostConnectFailure?
    private var sshTunnelProcess: Process?
    private var sshLocalSocketPath: String?
    private var closed = false
    private var nextRPCID: UInt64 = 1
    private var nextStreamID: UInt32 = 1
    private var pendingRPCs: [String: PendingRPC] = [:]
    private var streams: [UInt32: StreamAssembly] = [:]
    private var cachedRemoteHomeDirs: [String] = []
    /// `server.version`'s `features`, once the server answered; `[]` from a server that lists none.
    private var knownFeatures: Set<String>?
    private var eventHandlers: [UUID: (ServerEventDTO, Data) -> Void] = [:]
    /// Set by `server.stopping`, cleared by the next connection (`isServerStopping`).
    private var stopping = false
    /// Set by `server.stopping` with `keep_terminals` (a restart handing the terminals to the next
    /// server), cleared by the next connection (`serverRestartKeepsTerminals`).
    private var restartKeepsTerminals = false
    /// From the last `server.info` this client read: whether a restart keeps the terminals, and
    /// when the server started (`terminalsOutliveConnection`, `serverStartedAt`).
    private var lastInfoSurvivesRestart = false
    private var lastStartedAt: Int64?
    /// The server that answered after this connection was lost did not take its terminals over
    /// (`noteTerminalsLost`).
    private var terminalsLost = false
    /// The server's state as last taken, with its events applied (`ServerClient+StateMirror.swift`).
    let stateMirrorLock = NSLock()
    var stateMirror = FugueServerStateMirror<ServerSessionSnapshotDTO>(defersTerminalChanges: true)
    private var feishuInboundHandler: (@Sendable (ServerFeishuInboundEvent) -> Void)?
    var onDisconnect: (() -> Void)?
    var remoteHostID: UUID?
    var remoteHostName: String?

    func remoteHomeDirectories() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return cachedRemoteHomeDirs
    }

    func setRemoteHomeDirectoriesForTesting(_ dirs: [String]) {
        let cleaned = Self.dedupedNonEmptyPaths(dirs)
        lock.lock()
        cachedRemoteHomeDirs = cleaned
        lock.unlock()
    }

    /// The server's capabilities beyond protocol 1 (`activity.v1`, `activity.ack`, …): nil until it
    /// has answered `server.version`, empty from a server that predates them.
    var features: Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        return knownFeatures
    }

    /// Whether the server resolves agent activity itself (`activity.v1`).
    var supportsActivity: Bool { features?.contains(serverActivityFeature) == true }

    func setFeaturesForTesting(_ features: Set<String>?) {
        lock.lock()
        knownFeatures = features
        lock.unlock()
    }

    /// Asks the server for its features (`server.version`) and keeps them.
    @discardableResult
    func refreshFeatures(timeout: TimeInterval = 3.0) -> Set<String>? {
        guard let data = try? callRaw(method: "server.version", timeout: timeout),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return features }
        let listed = Set((object["features"] as? [String]) ?? [])
        lock.lock()
        knownFeatures = listed
        lock.unlock()
        return listed
    }

    /// Learns the features of a server just connected to, off the caller's thread.
    private func learnFeaturesSoon() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.refreshFeatures()
        }
    }

    private func recordServerInfo(_ info: ServerInfoDTO) {
        lock.lock()
        if let listed = info.features { knownFeatures = Set(listed) }
        lastInfoSurvivesRestart = info.terminalsSurviveRestart
        lastStartedAt = info.started_at_ms
        lock.unlock()
        let dirs = Self.dedupedNonEmptyPaths([info.home_dir, info.canonical_home_dir].compactMap { $0 })
        guard !dirs.isEmpty else { return }
        lock.lock()
        cachedRemoteHomeDirs = dirs
        lock.unlock()
    }

    private static func dedupedNonEmptyPaths(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidate in raw {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        self.socketPath = stateDirectory.appendingPathComponent("server.sock").path
        self.controlSocketPath = stateDirectory.appendingPathComponent("control.sock").path
    }

    init(remoteHostID: UUID, remoteHostName: String) {
        let dir = FugueServerRuntime.defaultStateDirectory()
        self.stateDirectory = dir
        self.socketPath = ""
        self.controlSocketPath = ""
        self.remoteHostID = remoteHostID
        self.remoteHostName = remoteHostName
    }

    deinit {
        disconnect()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return (fd >= 0 || wsTask != nil) && !closed
    }

    static let serverStoppingEvent = "server.stopping"

    /// The server announced it is stopping (`server.stopping`, from whatever stops it: the menu bar
    /// helper, another client's `server.shutdown`, SIGTERM): its terminals end next, while this
    /// connection is still up. Set as the frame is read, before any handler hears it, so a save
    /// made from then on knows the agents it finds gone were ended by the server. A server that
    /// predates the event never sets it; its going away shows only as `isConnected` turning false.
    var isServerStopping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    func noteServerStoppingForTesting(keepingTerminals: Bool = false) {
        lock.lock()
        if keepingTerminals { restartKeepsTerminals = true } else { stopping = true }
        lock.unlock()
    }

    /// The server announced a restart that hands its terminals to the next server
    /// (`server.stopping` with `keep_terminals`): their programs keep running, and the next server
    /// runs them with the same ids. Not a stop: `isServerStopping` stays false.
    var serverRestartKeepsTerminals: Bool {
        lock.lock()
        defer { lock.unlock() }
        return restartKeepsTerminals
    }

    /// Whether the terminals of this connection's server live on when the connection is lost: the
    /// server announced a restart that keeps them, or, having announced no stop, its last
    /// `server.info` said a restart keeps them (PTY holders; a crash leaves them to the next
    /// server too). False for a server without holders and after a real stop's
    /// `server.stopping`: then its terminals end with it, as before holders.
    var terminalsOutliveConnection: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopping && !terminalsLost && (restartKeepsTerminals || lastInfoSurvivesRestart)
    }

    /// The server that answers now does not run this lost connection's terminals (it started
    /// fresh, or no longer has them): they count as ended from here on, as before holders.
    func noteTerminalsLost() {
        lock.lock()
        terminalsLost = true
        lock.unlock()
    }

    /// `server.info`'s `started_at_ms` as this client last read it.
    var serverStartedAt: Int64? {
        lock.lock()
        defer { lock.unlock() }
        return lastStartedAt
    }

    /// Locates the `fugue-server` binary in the app bundle, environment override, or repo target dir.
    static func resolveServerBinary() -> String? {
        if let env = ProcessInfo.processInfo.environment["FUGUE_SERVER_BIN"],
           !env.isEmpty, FileManager.default.isExecutableFile(atPath: env) {
            return env
        }
        if Bundle.main.bundleURL.pathExtension == "app",
           let bundled = FugueInstall.serverBinary(in: Bundle.main.bundleURL) {
            return bundled
        }
        // Dev checkout lookup relative to executable or CWD
        var searchBases: [URL] = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            Bundle.main.bundleURL.deletingLastPathComponent(),
        ]
        if let execPath = CommandLine.arguments.first {
            var dir = URL(fileURLWithPath: execPath).deletingLastPathComponent()
            for _ in 0..<5 {
                searchBases.append(dir)
                dir = dir.deletingLastPathComponent()
            }
        }
        for base in searchBases {
            for rel in ["server/target/release/fugue-server", "server/target/debug/fugue-server", "fugue-server"] {
                let candidate = base.appendingPathComponent(rel).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Connects to an existing `fugue-server`, or spawns a detached daemon and connects.
    func connectOrLaunch(shellIntegrationDir: String? = nil) throws {
        if tryConnect() {
            return
        }
        guard let binary = Self.resolveServerBinary() else {
            throw FugueServerError.serverBinaryNotFound
        }
        try FileManager.default.createDirectory(
            at: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let args = Self.launchArguments(
            stateDirectory: stateDirectory,
            socketPath: socketPath,
            controlSocketPath: controlSocketPath,
            shellIntegrationDir: shellIntegrationDir
        )
        try spawnDetachedServer(executable: binary, arguments: args)
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if tryConnect() {
                return
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
        throw FugueServerError.launchFailed(L(format: "Timed out waiting for %@", socketPath))
    }

    /// The arguments for a detached `fugue-server`. In the default runtime directory
    /// (`/tmp/fugue-<uid>`) the server picks its own directories: sockets, pid and log there, and
    /// its settings, token, relay identity and Feishu bindings in
    /// `~/Library/Application Support/Fugue/server`, which survives a reboot. Any other directory
    /// (`--state-dir`, `FUGUE_STATE_DIR`, a dev build's pinned folder) is passed as `--state-dir`
    /// and holds everything, so such an instance never shares the installed Fugue's settings.
    static func launchArguments(
        stateDirectory: URL,
        socketPath: String,
        controlSocketPath: String,
        shellIntegrationDir: String?,
        defaultRuntimeDirectory: String = LocalControlSocket.directory
    ) -> [String] {
        var args: [String] = []
        if !isSameDirectory(stateDirectory.path, defaultRuntimeDirectory) {
            args += ["--state-dir", stateDirectory.path]
        }
        args += ["--socket", socketPath, "--control-socket", controlSocketPath]
        if let shellIntegrationDir, !shellIntegrationDir.isEmpty {
            args += ["--shell-integration-dir", shellIntegrationDir]
        }
        return args
    }

    /// `/tmp/fugue-501`, `/tmp/fugue-501/` and `/private/tmp/fugue-501` are one directory.
    static func isSameDirectory(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ path: String) -> String {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return normalized(lhs) == normalized(rhs)
    }

    /// Connects directly to an already-running server at `socketPath`.
    @discardableResult
    func tryConnect() -> Bool {
        guard !socketPath.isEmpty else { return false }
        return connectUnixSocket(path: socketPath)
    }

    @discardableResult
    func connectUnixSocket(path: String) -> Bool {
        lock.lock()
        if (fd >= 0 || wsTask != nil) && !closed {
            lock.unlock()
            return true
        }
        lock.unlock()

        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        var nosig: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        guard let addr = try? LocalControlSocket.address(path) else {
            Darwin.close(sock)
            return false
        }
        var copy = addr
        let connected = withUnsafePointer(to: &copy) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(sock)
            return false
        }

        lock.lock()
        self.fd = sock
        self.closed = false
        self.stopping = false
        self.restartKeepsTerminals = false
        lock.unlock()

        startReadLoop(descriptor: sock)
        learnFeaturesSoon()
        return true
    }

    /// Connects to a remote `fugue-server` over `/v1/ws` speaking the unified 12-byte binary frame protocol.
    func connectWebSocket(
        wsURL: URL,
        bearerToken: String? = nil,
        timeout: TimeInterval = 8.0,
        verifyPing: Bool = true
    ) throws {
        disconnect()

        var finalURL = wsURL
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            if var comps = URLComponents(url: wsURL, resolvingAgainstBaseURL: false) {
                var items = comps.queryItems ?? []
                if !items.contains(where: { $0.name == "token" }) {
                    items.append(URLQueryItem(name: "token", value: token))
                    comps.queryItems = items
                    if let updated = comps.url { finalURL = updated }
                }
            }
        }

        var request = URLRequest(url: finalURL, timeoutInterval: timeout)
        if let token = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = 0
        if let host = wsURL.host?.lowercased(), Self.isDirectLANHost(host) {
            // Avoid system HTTP proxies intercepting direct LAN / loopback connections
            config.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = FugueWireFrame.maxPayloadLength + FugueWireFrame.headerLength

        lock.lock()
        self.wsSession = session
        self.wsTask = task
        self.connectFailure = nil
        self.closed = false
        self.stopping = false
        lock.unlock()

        task.resume()
        startWebSocketReceiveLoop(task: task)

        if verifyPing {
            // Verify handshake + auth with a `server.ping` RPC round-trip
            do {
                _ = try callRaw(method: "server.ping", timeout: timeout)
            } catch {
                disconnect()
                // It took the connection and says nothing: the same as the socket's own timeout.
                if case FugueServerError.rpcTimeout = error { throw FugueServerError.unreachable(.timedOut) }
                throw error
            }
        }
        learnFeaturesSoon()
    }

    private static let sshLedgerLock = NSLock()

    private struct SSHTunnelLedgerEntry: Codable {
        var ownerPID: Int32
        var sshPID: Int32
        var socketPath: String
    }

    /// Debug builds only: an ssh config file (`ssh -F`) the harnesses point at a scratch sshd, with
    /// a scratch key and no agent. The control sockets, ledger and forwarded sockets then go in a
    /// folder beside it, never `/tmp/fugue-<uid>` (the user's running Fugue uses that one).
    private static var debugSSHConfig: String? {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["FUGUE_SSH_CONFIG"], !path.isEmpty { return path }
        #endif
        return nil
    }

    private static var sshConfigArgs: [String] {
        debugSSHConfig.map { ["-F", $0] } ?? []
    }

    private static var sshControlDirectory: String {
        if let config = debugSSHConfig {
            return (config as NSString).deletingLastPathComponent + "/app-ssh"
        }
        return "/tmp/fugue-\(getuid())"
    }

    private static var sshLocalSocketDirectory: String {
        debugSSHConfig == nil ? "/tmp" : sshControlDirectory
    }

    private static var sshLedgerPath: String {
        sshControlDirectory + "/ssh-tunnels.json"
    }

    private static func sshControlMasterArgs() -> [String] {
        let dir = sshControlDirectory
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // `%C` is a 40-char SHA1 hash of (%l%h%p%r), keeping the full path ~58 bytes (< 104B sun_path).
        // Whichever ssh becomes the master (the probe, usually) checks its connection every 15 s
        // and ends after three unanswered checks: a master on a dead connection (the Mac slept,
        // the network changed) would otherwise hold every later try.
        return [
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=\(dir)/cm-%C",
            "-o", "ControlPersist=120",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
        ]
    }

    private static func isSSHProcess(pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return false }
        let path = String(cString: buf)
        return path.hasSuffix("/ssh")
    }

    /// Reaps orphaned `ssh -N -L /tmp/fg-ssh-*.sock` tunnels left behind by dead Fugue instances.
    static func reapOrphanedSSHTunnels() {
        sshLedgerLock.lock()
        defer { sshLedgerLock.unlock() }
        let me = getpid()
        let ledgerURL = URL(fileURLWithPath: sshLedgerPath)
        guard let data = try? Data(contentsOf: ledgerURL),
              let entries = try? JSONDecoder().decode([SSHTunnelLedgerEntry].self, from: data) else {
            return
        }
        var alive: [SSHTunnelLedgerEntry] = []
        for entry in entries {
            let ownerDead = entry.ownerPID != me && kill(entry.ownerPID, 0) != 0 && errno == ESRCH
            let sshDead = kill(entry.sshPID, 0) != 0 && errno == ESRCH
            if ownerDead {
                if !sshDead && isSSHProcess(pid: entry.sshPID) {
                    kill(entry.sshPID, SIGTERM)
                }
                try? FileManager.default.removeItem(atPath: entry.socketPath)
            } else if sshDead {
                try? FileManager.default.removeItem(atPath: entry.socketPath)
            } else {
                alive.append(entry)
            }
        }
        if alive.count != entries.count, let encoded = try? JSONEncoder().encode(alive) {
            try? encoded.write(to: ledgerURL, options: .atomic)
        }
    }

    private static func recordSSHTunnel(sshPID: Int32, socketPath: String) {
        guard sshPID > 1 else { return }
        sshLedgerLock.lock()
        defer { sshLedgerLock.unlock() }
        let dir = sshControlDirectory
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let ledgerURL = URL(fileURLWithPath: sshLedgerPath)
        var entries = (try? Data(contentsOf: ledgerURL))
            .flatMap { try? JSONDecoder().decode([SSHTunnelLedgerEntry].self, from: $0) } ?? []
        entries.removeAll { $0.sshPID == sshPID || $0.socketPath == socketPath }
        entries.append(SSHTunnelLedgerEntry(ownerPID: getpid(), sshPID: sshPID, socketPath: socketPath))
        if let encoded = try? JSONEncoder().encode(entries) {
            try? encoded.write(to: ledgerURL, options: .atomic)
        }
    }

    private static func removeSSHTunnelRecord(sshPID: Int32?, socketPath: String?) {
        guard sshPID != nil || socketPath != nil else { return }
        sshLedgerLock.lock()
        defer { sshLedgerLock.unlock() }
        let ledgerURL = URL(fileURLWithPath: sshLedgerPath)
        guard let data = try? Data(contentsOf: ledgerURL),
              var entries = try? JSONDecoder().decode([SSHTunnelLedgerEntry].self, from: data) else {
            return
        }
        let before = entries.count
        entries.removeAll { entry in
            (sshPID != nil && entry.sshPID == sshPID) || (socketPath != nil && entry.socketPath == socketPath)
        }
        if entries.count != before, let encoded = try? JSONEncoder().encode(entries) {
            try? encoded.write(to: ledgerURL, options: .atomic)
        }
    }

    /// Connects to a remote `fugue-server` over SSH Unix-socket forwarding (`ssh -N -L local:remote`).
    /// Auto-discovers (and if installed, starts) `fugue-server` on the remote host.
    /// Uses OpenSSH ControlMaster multiplexing so the tunnel reuses the probe's SSH session (~20ms).
    func connectSSH(
        sshTarget: String,
        port: Int? = nil,
        remoteSocketOverride: String? = nil,
        timeout: TimeInterval = 15.0,
        verifyPing: Bool = true
    ) throws {
        disconnect()
        Self.reapOrphanedSSHTunnels()

        let remoteSock: String
        if let explicit = remoteSocketOverride, !explicit.isEmpty {
            remoteSock = explicit
        } else {
            remoteSock = try Self.probeOrStartRemoteSSHServer(sshTarget: sshTarget, port: port, timeout: timeout)
        }

        let shortID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let localSock = "\(Self.sshLocalSocketDirectory)/fg-ssh-\(shortID).sock"
        try? FileManager.default.removeItem(atPath: localSock)

        let tunnel = Process()
        tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = Self.sshConfigArgs + [
            "-N",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StreamLocalBindUnlink=yes",
        ] + Self.sshControlMasterArgs()
        if let port {
            args.append(contentsOf: ["-p", "\(port)"])
        }
        args.append(contentsOf: ["-L", "\(localSock):\(remoteSock)", sshTarget])
        tunnel.arguments = args
        let errPipe = Pipe()
        tunnel.standardInput = FileHandle.nullDevice
        tunnel.standardOutput = FileHandle.nullDevice
        tunnel.standardError = errPipe
        try tunnel.run()
        Self.recordSSHTunnel(sshPID: tunnel.processIdentifier, socketPath: localSock)

        // Wait for the forwarded local UDS socket to appear with fast exponential backoff (5ms..40ms).
        let deadline = Date().addingTimeInterval(min(timeout, 10.0))
        var connected = false
        var pollDelay: TimeInterval = 0.005
        while Date() < deadline {
            if !tunnel.isRunning {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                Self.removeSSHTunnelRecord(sshPID: tunnel.processIdentifier, socketPath: localSock)
                try? FileManager.default.removeItem(atPath: localSock)
                throw FugueServerError.launchFailed(msg.isEmpty ? "SSH tunnel exited before connecting" : msg)
            }
            if FileManager.default.fileExists(atPath: localSock), connectUnixSocket(path: localSock) {
                connected = true
                break
            }
            Thread.sleep(forTimeInterval: pollDelay)
            pollDelay = min(pollDelay * 1.6, 0.04)
        }

        guard connected else {
            if tunnel.isRunning { tunnel.terminate() }
            Self.removeSSHTunnelRecord(sshPID: tunnel.processIdentifier, socketPath: localSock)
            try? FileManager.default.removeItem(atPath: localSock)
            throw FugueServerError.launchFailed(L(format: "Timed out opening SSH tunnel to %@", sshTarget))
        }

        lock.lock()
        self.sshTunnelProcess = tunnel
        self.sshLocalSocketPath = localSock
        lock.unlock()

        if verifyPing {
            do {
                _ = try callRaw(method: "server.ping", timeout: 5.0)
            } catch {
                disconnect()
                throw error
            }
        }
    }

    static func isDirectLANHost(_ host: String) -> Bool {
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        if host.hasPrefix("10.") || host.hasPrefix("192.168.") {
            return true
        }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        if host.hasPrefix("100.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (64...127).contains(second) {
                return true
            }
        }
        return false
    }

    private static func probeOrStartRemoteSSHServer(sshTarget: String, port: Int?, timeout: TimeInterval) throws -> String {
        let probeScript = """
        set -eu
        export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
        find_sock() {
          for s in "$HOME/.local/state/fugue/server.sock" "${XDG_RUNTIME_DIR:-/nonexistent}/fugue/server.sock" "/tmp/fugue-$(id -u)/server.sock"; do
            if [ -S "$s" ]; then
              printf 'FUGUE_REMOTE_SOCK=%s\\n' "$s"
              return 0
            fi
          done
          return 1
        }
        if find_sock; then exit 0; fi
        if command -v fugue-server >/dev/null 2>&1; then
          mkdir -p "$HOME/.local/state/fugue"
          nohup fugue-server --state-dir "$HOME/.local/state/fugue" >>"$HOME/.local/state/fugue/server.log" 2>&1 </dev/null &
          i=0
          while [ "$i" -lt 40 ]; do
            if find_sock; then exit 0; fi
            sleep 0.1
            i=$((i + 1))
          done
          echo "FUGUE_ERR=fugue-server started but socket did not appear" >&2
          exit 1
        fi
        echo "FUGUE_ERR=fugue-server not found on remote host (install at ~/.local/bin/fugue-server)" >&2
        exit 1
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = sshConfigArgs + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"] + sshControlMasterArgs()
        if let port { args.append(contentsOf: ["-p", "\(port)"]) }
        args.append(contentsOf: [sshTarget, "sh", "-c", probeScript])
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        let deadline = Date().addingTimeInterval(timeout)
        var waitStep: TimeInterval = 0.005
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: waitStep)
            waitStep = min(waitStep * 1.5, 0.04)
        }
        if proc.isRunning {
            proc.terminate()
            throw FugueServerError.launchFailed(L(format: "Timed out reaching %@ over SSH", sshTarget))
        }

        let outStr = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errStr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        for line in outStr.split(separator: "\n") {
            if line.hasPrefix("FUGUE_REMOTE_SOCK=") {
                return String(line.dropFirst("FUGUE_REMOTE_SOCK=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let detail = errStr
            .replacingOccurrences(of: "FUGUE_ERR=", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw FugueServerError.launchFailed(detail.isEmpty ? L(format: "Could not reach fugue-server on %@", sshTarget) : detail)
    }

    /// What a call answers when the connection is not there: why it failed, when that is known.
    private var connectionError: FugueServerError {
        lock.withLock { connectFailure }.map(FugueServerError.unreachable) ?? .notConnected
    }

    /// Keeps why `task` failed, unless another connection has taken its place.
    private func noteFailure(_ error: any Error, of task: URLSessionWebSocketTask) {
        guard let failure = HostConnectFailure(error, response: task.response) else { return }
        lock.withLock { if wsTask === task, connectFailure == nil { connectFailure = failure } }
    }

    func disconnect() {
        lock.lock()
        let gone = connectFailure.map(FugueServerError.unreachable) ?? .notConnected
        let wasConnected = (fd >= 0 || wsTask != nil) && !closed
        closed = true
        let descriptor = fd
        fd = -1
        let task = wsTask
        wsTask = nil
        let session = wsSession
        wsSession = nil
        let tunnel = sshTunnelProcess
        sshTunnelProcess = nil
        let localTunnelSock = sshLocalSocketPath
        sshLocalSocketPath = nil
        let pending = pendingRPCs
        pendingRPCs.removeAll()
        streams.removeAll()
        let disconnectCallback = wasConnected ? onDisconnect : nil
        lock.unlock()

        if descriptor >= 0 {
            Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
        if let task {
            task.cancel(with: .normalClosure, reason: nil)
        }
        session?.invalidateAndCancel()
        if let tunnel {
            let sshPID = tunnel.processIdentifier
            if tunnel.isRunning {
                tunnel.terminate()
            }
            Self.removeSSHTunnelRecord(sshPID: sshPID, socketPath: localTunnelSock)
        } else if let localTunnelSock {
            Self.removeSSHTunnelRecord(sshPID: nil, socketPath: localTunnelSock)
        }
        if let localTunnelSock {
            try? FileManager.default.removeItem(atPath: localTunnelSock)
        }
        for entry in pending.values {
            entry.result = .failure(gone)
            entry.semaphore.signal()
        }
        if let disconnectCallback {
            DispatchQueue.main.async {
                disconnectCallback()
            }
        }
    }

    @discardableResult
    func addEventHandler(_ handler: @escaping (ServerEventDTO, Data) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        eventHandlers[id] = handler
        lock.unlock()
        return id
    }

    func removeEventHandler(_ id: UUID) {
        lock.lock()
        eventHandlers.removeValue(forKey: id)
        lock.unlock()
    }

    // MARK: - RPC

    func callRaw(method: String, params: [String: Any] = [:], timeout: TimeInterval = 5.0) throws -> Data {
        guard isConnected else { throw connectionError }
        let rpcID: String
        let pending = PendingRPC()
        lock.lock()
        rpcID = "c\(nextRPCID)"
        nextRPCID &+= 1
        pendingRPCs[rpcID] = pending
        lock.unlock()

        let body: [String: Any] = ["id": rpcID, "method": method, "params": params]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let frame = FugueWireFrame(kind: .rpcRequest, streamID: 0, payload: payload)
        guard writeFrame(frame) else {
            lock.lock()
            pendingRPCs.removeValue(forKey: rpcID)
            lock.unlock()
            throw connectionError
        }

        let waitResult = pending.semaphore.wait(timeout: .now() + timeout)
        lock.lock()
        pendingRPCs.removeValue(forKey: rpcID)
        lock.unlock()
        guard waitResult == .success else {
            throw FugueServerError.rpcTimeout(method)
        }
        switch pending.result {
        case .success(let data): return data
        case .failure(let err): throw err
        case .none: throw FugueServerError.invalidResponse
        }
    }

    func callDecodable<T: Decodable>(_ type: T.Type, method: String, params: [String: Any] = [:], timeout: TimeInterval = 5.0) throws -> T {
        let raw = try callRaw(method: method, params: params, timeout: timeout)
        // The server's state DTOs have readers of their own (`ServerDTODecoding.swift`).
        if let readable = T.self as? any ServerJSONReadable.Type, let read = try readable.decodeServerDTO(raw) as? T {
            return read
        }
        return try JSONDecoder().decode(T.self, from: raw)
    }

    /// The server's whole state, taken now (and kept, with its events applied, for
    /// `sessionSnapshot`).
    func fetchState() throws -> ServerStateSnapshotDTO {
        stateMirrorLock.withLock { stateMirror.beginFetch() }
        var state: ServerStateSnapshotDTO
        do {
            state = try callDecodable(ServerStateSnapshotDTO.self, method: "server.state")
        } catch {
            stateMirrorLock.withLock { _ = stateMirror.finishFetch(nil) }
            throw error
        }
        if let applied = stateMirrorLock.withLock({ stateMirror.finishFetch(state.sessions) }) {
            state.sessions = applied
        }
        return state
    }

    func fetchServerInfo(timeout: TimeInterval = 2.0) throws -> ServerInfoDTO {
        let info = try callDecodable(ServerInfoDTO.self, method: "server.info", timeout: timeout)
        recordServerInfo(info)
        return info
    }

    func requestServerShutdown(timeout: TimeInterval = 2.0) throws {
        _ = try callRaw(method: "server.shutdown", timeout: timeout)
    }

    /// `server.restart {keep_terminals: true}`: the server hands its terminals to the next server
    /// and exits; whoever starts the next one finds them. Throws when the server refuses (a
    /// terminal it started itself would end) or does not answer.
    func requestServerRestartKeepingTerminals(timeout: TimeInterval = 4.0) throws {
        _ = try callRaw(method: "server.restart", params: ["keep_terminals": true], timeout: timeout)
    }

    /// `restored`: the session is reopened by a session restore, so the server does not count a
    /// done its agents report while resuming as a newly finished turn (`activity.restored`).
    /// `feishuDefaultRoute`: the default Feishu group of the new session's tabs; `feishuRoute`:
    /// where its first tab's topics open when that tab does not simply inherit it
    /// (`feishu_routes.v1`; an older server ignores both). `restoredFromBlockID`: the previous
    /// run's block id replaced by the first tab's initial pane (`feishu_groups.rebind.v1`; an
    /// older server ignores it).
    func createSession(label: String? = nil, cwd: String? = nil, command: [String]? = nil, cols: UInt16 = 80, rows: UInt16 = 24,
                       restored: Bool = false, feishuDefaultRoute: FeishuGroupDefaultRoute? = nil,
                       feishuRoute: ServerNewTabFeishuRoute? = nil,
                       restoredFromBlockID: String? = nil,
                       restoredFromSessionID: String? = nil) throws -> ServerSessionSnapshotDTO {
        var params: [String: Any] = ["cols": Int(cols), "rows": Int(rows)]
        if restored { params["restored"] = true }
        if let feishuDefaultRoute { params["feishu_default_route"] = feishuDefaultRoute.serverJSON }
        if let feishuRoute { params["feishu_route"] = feishuRoute.jsonValue }
        if let restoredFromBlockID, !restoredFromBlockID.isEmpty { params["restored_from_block_id"] = restoredFromBlockID }
        if let restoredFromSessionID, !restoredFromSessionID.isEmpty { params["restored_from_session_id"] = restoredFromSessionID }
        if let label, !label.isEmpty { params["label"] = label }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let command, !command.isEmpty { params["command"] = command }
        return try callDecodable(ServerSessionSnapshotDTO.self, method: "session.create", params: params)
    }

    /// `feishuRoute`: where the tab's Feishu topics open when it does not simply inherit its
    /// session's default group (`feishu_routes.v1`; an older server ignores it).
    /// `restoredFromBlockID`: the previous run's block id replaced by this tab's initial pane
    /// (`feishu_groups.rebind.v1`; an older server ignores it).
    func newWindow(sessionID: String, label: String? = nil, cwd: String? = nil, command: [String]? = nil, focus: Bool = true, cols: UInt16 = 80, rows: UInt16 = 24,
                   restored: Bool = false, feishuRoute: ServerNewTabFeishuRoute? = nil,
                   restoredFromBlockID: String? = nil) throws -> ServerBlockSnapshotDTO {
        var params: [String: Any] = ["session_id": sessionID, "focus": focus, "cols": Int(cols), "rows": Int(rows)]
        if restored { params["restored"] = true }
        if let feishuRoute { params["feishu_route"] = feishuRoute.jsonValue }
        if let restoredFromBlockID, !restoredFromBlockID.isEmpty { params["restored_from_block_id"] = restoredFromBlockID }
        if let label, !label.isEmpty { params["label"] = label }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let command, !command.isEmpty { params["command"] = command }
        return try callDecodable(ServerBlockSnapshotDTO.self, method: "window.new", params: params)
    }

    /// `splitID`: the id of the divider the app draws for the split, so the ratios it sends later
    /// (`setSplitRatios`) name the server's split. `restoredFromBlockID`: the previous run's block
    /// id replaced by the new split pane (`feishu_groups.rebind.v1`; an older server ignores it).
    func splitBlock(anchorBlockID: String, direction: String, ratio: Double = 0.5, cwd: String? = nil, command: [String]? = nil, label: String? = nil, focus: Bool = true,
                    restored: Bool = false, splitID: UUID? = nil,
                    restoredFromBlockID: String? = nil) throws -> ServerBlockSnapshotDTO {
        var params: [String: Any] = ["block_id": anchorBlockID, "direction": direction, "ratio": ratio, "focus": focus]
        if restored { params["restored"] = true }
        if let splitID { params["split_id"] = splitID.uuidString }
        if let restoredFromBlockID, !restoredFromBlockID.isEmpty { params["restored_from_block_id"] = restoredFromBlockID }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let command, !command.isEmpty { params["command"] = command }
        if let label, !label.isEmpty { params["label"] = label }
        return try callDecodable(ServerBlockSnapshotDTO.self, method: "block.split", params: params)
    }

    /// Zooms (or restores) a block in its window (`block.zoom`): the Web Shell shows it too.
    func zoomBlock(blockID: String, enabled: Bool) throws {
        _ = try callRaw(method: "block.zoom", params: ["block_id": blockID, "zoom": enabled])
    }

    /// A tab's tiled layout and floating layers as this app has them after a float, dock, move,
    /// resize or minimize (`window.set_floating`, `floating.v1`). The server refuses a layout that
    /// does not hold exactly the window's blocks.
    func setFloating(windowID: String, layout: ServerLayoutNodeDTO, floating: [ServerFloatingLayerDTO], focusedBlockID: String?) throws {
        let encoder = JSONEncoder()
        let layoutObject = try JSONSerialization.jsonObject(with: encoder.encode(layout))
        let floatingObject = try JSONSerialization.jsonObject(with: encoder.encode(floating))
        var params: [String: Any] = ["window_id": windowID, "layout": layoutObject, "floating": floatingObject]
        if let focusedBlockID { params["focused_block_id"] = focusedBlockID }
        _ = try callRaw(method: "window.set_floating", params: params)
    }

    /// Divider ratios by split id (`window.set_ratios`); ids the server does not have are skipped.
    func setSplitRatios(_ ratios: [UUID: Double]) throws {
        guard !ratios.isEmpty else { return }
        var byID: [String: Double] = [:]
        for (id, ratio) in ratios { byID[id.uuidString] = ratio }
        _ = try callRaw(method: "window.set_ratios", params: ["ratios": byID])
    }

    func closeBlock(blockID: String) {
        _ = try? callRaw(method: "block.close", params: ["block_id": blockID])
    }

    func closeWindow(windowID: String) {
        _ = try? callRaw(method: "window.close", params: ["window_id": windowID])
    }

    func destroySession(sessionID: String) {
        _ = try? callRaw(method: "session.destroy", params: ["session_id": sessionID])
    }

    func setBlockLabel(blockID: String, label: String) {
        _ = try? callRaw(method: "block.rename", params: ["block_id": blockID, "label": label])
    }

    /// Moves a window and its running blocks to the session `toSessionID` (`window.move`), so
    /// the server's sessions agree with the tab menu's Move Tab to. With `create` the server makes
    /// that session, labelled `label`. Returns the destination as the server now has it.
    @discardableResult
    func moveWindow(windowID: String, toSessionID: String, create: Bool = false, label: String? = nil,
                    index: Int? = nil, focus: Bool = true) throws -> ServerSessionSnapshotDTO {
        var params: [String: Any] = ["window_id": windowID, "to_session_id": toSessionID, "create": create, "focus": focus]
        if let label, !label.isEmpty { params["label"] = label }
        if let index { params["index"] = max(0, index) }
        return try callDecodable(ServerSessionSnapshotDTO.self, method: "window.move", params: params)
    }

    /// Puts a session's windows in the order Fugue shows its tabs (`session.reorder_windows`), so
    /// rebuilding the session from the server keeps Move Tab Up / Down and a dragged tab's place.
    func reorderWindows(sessionID: String, windowIDs: [String]) throws {
        _ = try callRaw(method: "session.reorder_windows", params: ["session_id": sessionID, "window_ids": windowIDs])
    }

    /// Puts the server's sessions in the order Fugue lists them (`session.reorder`), so a Fugue
    /// that attaches later lists them the same way.
    func reorderSessions(sessionIDs: [String]) throws {
        _ = try callRaw(method: "session.reorder", params: ["session_ids": sessionIDs])
    }

    func setWindowLabel(windowID: String, label: String) {
        _ = try? callRaw(method: "window.rename", params: ["window_id": windowID, "label": label])
    }

    func setSessionLabel(sessionID: String, label: String) {
        _ = try? callRaw(method: "session.set_label", params: ["session_id": sessionID, "label": label])
    }

    /// Tells the server the block's reports were shown, so every client counts them as seen. Off
    /// the caller's thread: a tab switch never waits on the server.
    func markBlockSeen(blockID: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = try? self?.callRaw(method: "block.mark_seen", params: ["block_id": blockID])
        }
    }

    /// Tells the server the user acted on the block (a click in it): its done or error becomes
    /// idle for every client (`block.acknowledge`, `activity.ack`). Off the caller's thread.
    func acknowledgeBlock(blockID: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = try? self?.callRaw(method: "block.acknowledge", params: ["block_id": blockID])
        }
    }

    /// Passes an agent's hook (Cursor's Stop) to the server that resolves the block's activity
    /// (`block.agent_hook`). Off the caller's thread.
    func forwardAgentHook(blockID: String, agent: String, event: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = try? self?.callRaw(method: "block.agent_hook",
                                   params: ["block_id": blockID, "agent": agent, "event": event])
        }
    }

    func resetBlock(blockID: String) {
        _ = try? callRaw(method: "block.reset", params: ["block_id": blockID])
    }

    // MARK: - Server configuration (`server-config.json`)

    func serverGetConfig() throws -> ServerConfigReplyDTO {
        try callDecodable(ServerConfigReplyDTO.self, method: "server.get_config")
    }

    /// Changes the fields in `patch` (`relay_enabled`, `relay_url`, `relay_auth_token`,
    /// `http_port`, `allow_lan`, `node_name`, …); the server saves and applies them at once.
    @discardableResult
    func serverSetConfig(_ patch: [String: Any]) throws -> ServerConfigReplyDTO {
        try callDecodable(ServerConfigReplyDTO.self, method: "server.set_config", params: patch)
    }

    // MARK: - Permanent Web Shell (served by fugue-server)

    /// `blockID` adds `pane=` to the link, so it opens that block.
    func webShellStatus(blockID: String? = nil) throws -> ServerWebShellStatusDTO {
        var params: [String: Any] = [:]
        if let blockID { params["block_id"] = blockID }
        return try callDecodable(ServerWebShellStatusDTO.self, method: "webshell.status", params: params)
    }

    @discardableResult
    func webShellSetEnabled(_ enabled: Bool) throws -> ServerWebShellStatusDTO {
        try callDecodable(ServerWebShellStatusDTO.self, method: "webshell.set_enabled", params: ["enabled": enabled])
    }

    /// A new permanent token: every link and browser session issued before stops working.
    @discardableResult
    func webShellRotate() throws -> ServerWebShellStatusDTO {
        try callDecodable(ServerWebShellStatusDTO.self, method: "webshell.rotate")
    }

    /// Hands the server the app's permanent token (and on/off), so links saved before the server
    /// served Web Shell keep their token. The server takes it only while it has none.
    @discardableResult
    func webShellAdoptToken(_ token: String, enabled: Bool) throws -> ServerWebShellStatusDTO {
        try callDecodable(
            ServerWebShellStatusDTO.self,
            method: "webshell.adopt_token",
            params: ["token": token, "enabled": enabled]
        )
    }

    // MARK: - Feishu RPC Helpers (Server-hosted Feishu Integration)

    func feishuGetConfig() throws -> ServerFeishuConfigDTO {
        try callDecodable(ServerFeishuConfigDTO.self, method: "feishu.get_config")
    }

    func feishuSetConfig(_ config: ServerFeishuConfigDTO) throws -> ServerFeishuStatusDTO {
        let data = try JSONEncoder().encode(config)
        let dict = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return try callDecodable(ServerFeishuStatusDTO.self, method: "feishu.set_config", params: dict)
    }

    func feishuStatus() throws -> ServerFeishuStatusDTO {
        try callDecodable(ServerFeishuStatusDTO.self, method: "feishu.status")
    }

    /// Replaces the server's routes for this app's topics with `routes`. Returns how many message
    /// ids they cover.
    @discardableResult
    /// `flatGroups`: the group chats this app binds to one tab, whose messages stay this app's.
    func feishuSetTopicRoutes(_ routes: [ServerFeishuTopicRouteDTO], flatGroups: [String] = []) throws -> Int {
        let data = try JSONEncoder().encode(routes)
        let list = try JSONSerialization.jsonObject(with: data)
        struct Reply: Decodable { var topic_route_count: Int }
        return try callDecodable(
            Reply.self,
            method: "feishu.set_topic_routes",
            params: ["routes": list, "flat_groups": flatGroups]
        ).topic_route_count
    }

    /// A one-time link to the server's web page for `blockID`; `workspace` also lets the page open
    /// the other terminals (the owner's own links only).
    func feishuCreateWebLink(blockID: String, writable: Bool = true, workspace: Bool = false) throws -> ServerFeishuWebLinkDTO {
        try callDecodable(
            ServerFeishuWebLinkDTO.self,
            method: "feishu.create_web_link",
            params: ["block_id": blockID, "writable": writable, "workspace": workspace]
        )
    }

    // MARK: - Inbound Feishu events

    /// Called on the connection's read thread, in the order the events arrive, for each Feishu
    /// event the server passes to this app.
    func setFeishuInboundHandler(_ handler: (@Sendable (ServerFeishuInboundEvent) -> Void)?) {
        lock.lock()
        feishuInboundHandler = handler
        lock.unlock()
    }

    /// This connection takes the server's inbound Feishu events from now on.
    func feishuSubscribeInbound() throws {
        _ = try callRaw(method: "feishu.subscribe_inbound")
    }

    /// Takes event `id`. Throws when the server no longer offers it (it handled it itself): the
    /// app must then leave it alone.
    func feishuClaimInbound(id: String) throws {
        _ = try callRaw(method: "feishu.inbound_claim", params: ["id": id], timeout: 3.0)
    }

    /// The answer to the card action `id` this app claimed: its toast or card, or nothing.
    func feishuAnswerInbound(id: String, response: [String: Any]?) throws {
        var params: [String: Any] = ["id": id]
        if let response { params["response"] = response }
        _ = try callRaw(method: "feishu.inbound_result", params: params, timeout: 3.0)
    }

    // MARK: - Block Streaming

    func subscribeBlock(blockID: String, handlers: BlockSubscriptionHandlers) -> UInt32 {
        lock.lock()
        let sid = nextStreamID
        nextStreamID &+= 1
        if nextStreamID == 0 { nextStreamID = 1 }
        streams[sid] = StreamAssembly(blockID: blockID, handlers: handlers)
        lock.unlock()

        let body: [String: Any] = ["block_id": blockID, "stream_id": Int(sid), "format": "ghostsnp"]
        if let payload = try? JSONSerialization.data(withJSONObject: body) {
            _ = writeFrame(FugueWireFrame(kind: .subscribeBlock, streamID: 0, payload: payload))
        }
        return sid
    }

    func unsubscribeBlock(blockID: String, streamID: UInt32) {
        lock.lock()
        streams.removeValue(forKey: streamID)
        lock.unlock()

        let body: [String: Any] = ["block_id": blockID, "stream_id": Int(streamID)]
        if let payload = try? JSONSerialization.data(withJSONObject: body) {
            _ = writeFrame(FugueWireFrame(kind: .unsubscribeBlock, streamID: 0, payload: payload))
        }
    }

    func sendPtyInput(streamID: UInt32, data: Data) {
        guard !data.isEmpty else { return }
        _ = writeFrame(FugueWireFrame(kind: .ptyInput, streamID: streamID, payload: data))
    }

    func sendPtyResize(blockID: String, cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
        let body: [String: Any] = [
            "block_id": blockID,
            "cols": Int(cols),
            "rows": Int(rows),
            "cell_width": Int(cellWidth),
            "cell_height": Int(cellHeight),
        ]
        if let payload = try? JSONSerialization.data(withJSONObject: body) {
            _ = writeFrame(FugueWireFrame(kind: .ptyResize, streamID: 0, payload: payload))
        }
    }

    // MARK: - Low-Level Framed IO

    private func writeFrame(_ frame: FugueWireFrame) -> Bool {
        let encoded = frame.encode()
        writeLock.lock()
        defer { writeLock.unlock() }
        lock.lock()
        let descriptor = fd
        let ws = wsTask
        let isClosed = closed
        lock.unlock()
        guard !isClosed else { return false }

        if let ws {
            let sem = DispatchSemaphore(value: 0)
            var sendOK = true
            ws.send(.data(encoded)) { [weak self] err in
                if let err {
                    sendOK = false
                    self?.noteFailure(err, of: ws)
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5.0)
            return sendOK
        }

        guard descriptor >= 0 else { return false }

        return encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func startWebSocketReceiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .data(let raw) = message {
                    autoreleasepool { self.decodeAndDispatchBinaryFrame(raw) }
                }
                self.lock.lock()
                let active = (self.wsTask === task && !self.closed)
                self.lock.unlock()
                if active {
                    self.startWebSocketReceiveLoop(task: task)
                }
            case .failure(let error):
                self.noteFailure(error, of: task)
                self.disconnect()
            }
        }
    }

    private func decodeAndDispatchBinaryFrame(_ raw: Data) {
        guard raw.count >= FugueWireFrame.headerLength else { return }
        let bytes = [UInt8](raw.prefix(FugueWireFrame.headerLength))
        guard bytes[0] == FugueWireFrame.protocolVersion,
              let kind = FugueFrameKind(rawValue: bytes[1]) else {
            return
        }
        let streamID = UInt32(bytes[4])
            | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16)
            | (UInt32(bytes[7]) << 24)
        let payloadLen = Int(
            UInt32(bytes[8])
                | (UInt32(bytes[9]) << 8)
                | (UInt32(bytes[10]) << 16)
                | (UInt32(bytes[11]) << 24)
        )
        guard payloadLen <= FugueWireFrame.maxPayloadLength,
              raw.count >= FugueWireFrame.headerLength + payloadLen else { return }
        let payload = raw.subdata(in: FugueWireFrame.headerLength..<(FugueWireFrame.headerLength + payloadLen))
        dispatchFrame(kind: kind, streamID: streamID, payload: payload)
    }

    private func startReadLoop(descriptor: Int32) {
        let thread = Thread { [weak self] in
            self?.readLoop(descriptor: descriptor)
        }
        thread.name = "fugue-server-client-read"
        thread.start()
    }

    private func readLoop(descriptor: Int32) {
        var header = [UInt8](repeating: 0, count: FugueWireFrame.headerLength)
        // One pool per frame: this thread lives as long as the connection, and the JSON parsing
        // and re-encoding of every reply and event autoreleases its objects. Without a pool they
        // stayed alive until the connection closed: ~140 MB of parsed replies after 6 hours.
        while autoreleasepool(invoking: { readAndDispatchFrame(descriptor, header: &header) }) {}
        disconnect()
    }

    /// Reads one frame and dispatches it; false when the connection ended or sent garbage.
    private func readAndDispatchFrame(_ descriptor: Int32, header: inout [UInt8]) -> Bool {
        guard readExact(descriptor, into: &header, count: FugueWireFrame.headerLength) else {
            return false
        }
        guard header[0] == FugueWireFrame.protocolVersion,
              let kind = FugueFrameKind(rawValue: header[1]) else {
            return false
        }
        let streamID = UInt32(header[4])
            | (UInt32(header[5]) << 8)
            | (UInt32(header[6]) << 16)
            | (UInt32(header[7]) << 24)
        let payloadLen = Int(
            UInt32(header[8])
                | (UInt32(header[9]) << 8)
                | (UInt32(header[10]) << 16)
                | (UInt32(header[11]) << 24)
        )
        guard payloadLen <= FugueWireFrame.maxPayloadLength else { return false }
        var payload = Data(count: payloadLen)
        if payloadLen > 0 {
            let ok = payload.withUnsafeMutableBytes { buf -> Bool in
                guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                return readExactPtr(descriptor, into: ptr, count: payloadLen)
            }
            guard ok else { return false }
        }
        dispatchFrame(kind: kind, streamID: streamID, payload: payload)
        return true
    }

    private func readExact(_ descriptor: Int32, into buffer: inout [UInt8], count: Int) -> Bool {
        buffer.withUnsafeMutableBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return false }
            return readExactPtr(descriptor, into: base, count: count)
        }
    }

    private func readExactPtr(_ descriptor: Int32, into ptr: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(descriptor, ptr.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private func dispatchFrame(kind: FugueFrameKind, streamID: UInt32, payload: Data) {
        switch kind {
        case .rpcResponse:
            // The result goes to the caller as the bytes the server sent (`FugueRPCEnvelope`):
            // it used to be parsed into Foundation objects here and written out again for the
            // caller to decode once more.
            guard let reply = FugueRPCEnvelope.parse(payload) else { return }
            lock.lock()
            let pending = pendingRPCs.removeValue(forKey: reply.id)
            lock.unlock()
            guard let pending else { return }
            if reply.ok {
                pending.result = .success(reply.resultBody)
            } else {
                pending.result = .failure(FugueServerError.rpcFailure(reply.error ?? "Unknown server error"))
            }
            pending.semaphore.signal()

        case .snapshotBegin:
            guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
            let seq = (obj["seq"] as? NSNumber)?.uint64Value ?? 0
            let cols = (obj["cols"] as? NSNumber)?.uint16Value ?? 80
            let rows = (obj["rows"] as? NSNumber)?.uint16Value ?? 24
            lock.lock()
            if var assembly = streams[streamID] {
                assembly.snapshotBuffer.removeAll(keepingCapacity: true)
                assembly.snapshotSeq = seq
                assembly.snapshotCols = cols
                assembly.snapshotRows = rows
                assembly.snapshotReady = false
                assembly.bufferedOutput.removeAll()
                streams[streamID] = assembly
            }
            lock.unlock()

        case .snapshotChunk:
            lock.lock()
            if var assembly = streams[streamID] {
                assembly.snapshotBuffer.append(payload)
                streams[streamID] = assembly
            }
            lock.unlock()

        case .snapshotReady:
            lock.lock()
            var snapData: Data?
            var snapSeq: UInt64 = 0
            var cols: UInt16 = 80
            var rows: UInt16 = 24
            var buffered: [(UInt64, Data)] = []
            var handlers: BlockSubscriptionHandlers?
            if var assembly = streams[streamID] {
                snapData = assembly.snapshotBuffer
                snapSeq = assembly.snapshotSeq
                cols = assembly.snapshotCols
                rows = assembly.snapshotRows
                buffered = assembly.bufferedOutput.filter { $0.0 > snapSeq }
                assembly.snapshotBuffer = Data()
                assembly.bufferedOutput.removeAll()
                assembly.snapshotReady = true
                handlers = assembly.handlers
                streams[streamID] = assembly
            }
            lock.unlock()

            if let snapData, let handlers {
                DispatchQueue.main.async {
                    handlers.onSnapshot(snapData, snapSeq, cols, rows)
                    for (seq, bytes) in buffered {
                        handlers.onOutput(seq, bytes)
                    }
                }
            }

        case .ptyOutput:
            guard payload.count >= 8 else { return }
            let seq: UInt64 = payload.withUnsafeBytes { raw in
                raw.loadUnaligned(as: UInt64.self).littleEndian
            }
            let chunk = payload.subdata(in: 8..<payload.count)
            lock.lock()
            var deliver: BlockSubscriptionHandlers?
            if var assembly = streams[streamID] {
                if assembly.snapshotReady {
                    if seq > assembly.snapshotSeq {
                        deliver = assembly.handlers
                    }
                } else {
                    assembly.bufferedOutput.append((seq, chunk))
                    streams[streamID] = assembly
                }
            }
            lock.unlock()
            if let deliver {
                DispatchQueue.main.async {
                    deliver.onOutput(seq, chunk)
                }
            }

        case .blockMeta:
            guard let meta = try? ServerBlockMetaDTO.decodeServerDTO(payload) else { return }
            lock.lock()
            let handlers = streams[streamID]?.handlers
            lock.unlock()
            if let handlers {
                DispatchQueue.main.async {
                    handlers.onMeta(meta)
                }
            }

        case .event:
            // The envelope is read without parsing the payload (`FugueServerEventFrame`); the
            // subscribers that use a payload decode it. It used to be decoded with JSONDecoder,
            // payload and all, for every frame.
            guard let frame = FugueServerEventFrame.parse(payload) else { return }
            // Only Feishu inbound events need the JSONSerialization parse below.
            if frame.name == "feishu.inbound",
               let inbound = ServerFeishuInboundEvent.decode(eventFrame: payload) {
                lock.lock()
                let handler = feishuInboundHandler
                lock.unlock()
                handler?(inbound)
                return
            }
            if frame.name == Self.serverStoppingEvent {
                // A restart that keeps the terminals is not a stop: they go on in the next server.
                let keeps = ServerStoppingDTO.read(frame.payload)?.keepsTerminals == true
                lock.lock()
                if keeps { restartKeepsTerminals = true } else { stopping = true }
                lock.unlock()
            }
            // The kept state follows every event, in the order they come, before any subscriber
            // hears it; a terminal's changes are only noted until the kept state is asked for.
            stateMirrorLock.withLock { _ = stateMirror.receive(frame) }
            guard let ev = ServerEventDTO(frame: frame) else { return }
            lock.lock()
            let listeners = Array(eventHandlers.values)
            lock.unlock()
            if !listeners.isEmpty {
                DispatchQueue.main.async {
                    for fn in listeners { fn(ev, payload) }
                }
            }

        default:
            break
        }
    }

    private func spawnDetachedServer(executable: String, arguments: [String]) throws {
        // Detached (quitting the app never ends the server) and its own responsible process, so
        // the privacy permissions of programs in its terminals are "Fugue Server"'s, not this
        // app's (`FugueServerSpawner`).
        let logPath = stateDirectory.appendingPathComponent("server.log").path
        try FugueServerSpawner.spawn(executable: executable, arguments: arguments, logPath: logPath)
    }
}

/// Live status of the local persistent `fugue-server` daemon.
enum FugueServerStatus: Equatable, Sendable {
    case starting
    case running(ServerInfoDTO)
    case restarting
    case stopped
    case unavailable(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var info: ServerInfoDTO? {
        if case .running(let dto) = self { return dto }
        return nil
    }
}

/// Reactive monitor keeping Diagnostics › Server page continuously synchronized with
/// `fugue-server` (mirroring the live server observer). The server's menu bar icon is the
/// "Fugue Server" helper's (`Fugue.app/Contents/Helpers/Fugue Server.app`), not this app's.
@MainActor
final class FugueServerMonitor: ObservableObject {
    static let shared = FugueServerMonitor()

    @Published private(set) var status: FugueServerStatus = .stopped

    private var timer: Timer?
    private let pollQueue = DispatchQueue(label: "local.fugue.server.monitor", qos: .utility)
    private var isPolling = false

    func startMonitoring() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        refreshNow()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    func updateStatus(_ next: FugueServerStatus) {
        if status != next {
            status = next
        }
    }

    /// Synchronous quick refresh used right as the status menu opens.
    @discardableResult
    func refreshSynchronously(timeout: TimeInterval = 0.6) -> FugueServerStatus {
        if let client = FugueServerRuntime.shared, client.isConnected,
           let info = try? client.fetchServerInfo(timeout: timeout) {
            updateStatus(.running(info))
            return status
        }
        // Try reconnecting if fugue-server was started externally
        let dir = FugueServerRuntime.shared?.stateDirectory ?? FugueServerRuntime.defaultStateDirectory()
        let probe = FugueServerClient(stateDirectory: dir)
        if probe.tryConnect(), let info = try? probe.fetchServerInfo(timeout: timeout) {
            FugueServerRuntime.shared = probe
            updateStatus(.running(info))
            return status
        }
        probe.disconnect()
        if case .starting = status { return status }
        if case .restarting = status { return status }
        if FugueServerClient.resolveServerBinary() == nil {
            updateStatus(.unavailable(L("Server binary not found")))
        } else {
            updateStatus(.stopped)
        }
        return status
    }

    func refreshNow() {
        guard !isPolling else { return }
        isPolling = true
        let existingClient = FugueServerRuntime.shared
        let dir = existingClient?.stateDirectory ?? FugueServerRuntime.defaultStateDirectory()

        pollQueue.async { [weak self] in
            var resolved: FugueServerStatus
            var reconnectedClient: FugueServerClient?

            if let existingClient, existingClient.isConnected,
               let info = try? existingClient.fetchServerInfo(timeout: 1.2) {
                resolved = .running(info)
            } else {
                let probe = FugueServerClient(stateDirectory: dir)
                if probe.tryConnect(), let info = try? probe.fetchServerInfo(timeout: 1.2) {
                    reconnectedClient = probe
                    resolved = .running(info)
                } else {
                    probe.disconnect()
                    if FugueServerClient.resolveServerBinary() == nil {
                        resolved = .unavailable(L("Server binary not found"))
                    } else {
                        resolved = .stopped
                    }
                }
            }

            Task { @MainActor in
                guard let self else { return }
                self.isPolling = false
                if let reconnectedClient {
                    FugueServerRuntime.shared = reconnectedClient
                } else if !resolved.isRunning, let existingClient, !existingClient.isConnected {
                    FugueServerRuntime.shared = nil
                }
                if case .starting = self.status, !resolved.isRunning { return }
                if case .restarting = self.status, !resolved.isRunning { return }
                self.updateStatus(resolved)
            }
        }
    }

    func startServerAsync(stateDirectory: URL? = nil, completion: (@MainActor (Bool) -> Void)? = nil) {
        updateStatus(.starting)
        let dir = stateDirectory ?? FugueServerRuntime.shared?.stateDirectory ?? FugueServerRuntime.defaultStateDirectory()
        let shellDir = FugueServerRuntime.lastShellIntegrationDir
        pollQueue.async { [weak self] in
            let client = FugueServerRuntime.bootstrapIfAvailable(stateDirectory: dir, shellIntegrationDir: shellDir)
            let info = try? client?.fetchServerInfo(timeout: 1.5)
            Task { @MainActor in
                if let info {
                    self?.updateStatus(.running(info))
                    completion?(true)
                } else {
                    self?.updateStatus(.unavailable(L("Failed to start Fugue Server")))
                    completion?(false)
                }
            }
        }
    }

    func restartServerAsync(stateDirectory: URL? = nil, completion: (@MainActor (Bool) -> Void)? = nil) {
        updateStatus(.restarting)
        let dir = stateDirectory ?? FugueServerRuntime.shared?.stateDirectory ?? FugueServerRuntime.defaultStateDirectory()
        pollQueue.async { [weak self] in
            let client = FugueServerRuntime.restartServer(stateDirectory: dir)
            let info = try? client?.fetchServerInfo(timeout: 1.5)
            Task { @MainActor in
                if let info {
                    self?.updateStatus(.running(info))
                    completion?(true)
                } else {
                    self?.updateStatus(.unavailable(L("Failed to restart Fugue Server")))
                    completion?(false)
                }
            }
        }
    }

    func stopServerAsync(completion: (@MainActor () -> Void)? = nil) {
        pollQueue.async { [weak self] in
            FugueServerRuntime.stopServer()
            Task { @MainActor in
                self?.updateStatus(.stopped)
                completion?()
            }
        }
    }
}

/// Global coordinator holding the active `FugueServerClient` for the frontend process.
enum FugueServerRuntime {
    /// Posted on the main queue when `shared` becomes a different client (the server was started
    /// or came back), so whatever runs through it (Feishu, the web terminal) can attach again.
    static let didConnectNotification = Notification.Name("FugueServerRuntimeDidConnect")

    static var shared: FugueServerClient? {
        didSet {
            guard let shared, shared !== oldValue else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: didConnectNotification, object: shared) }
        }
    }
    static var lastShellIntegrationDir: String?
    static var activeStateDirectory: URL?

    /// Whether this build may run terminals in its own process. Release builds (Fugue, FugueQA)
    /// run every terminal in `fugue-server` and never fall back to local PTYs: without a server
    /// they open no terminal and say so. Debug builds (Fugue Dev, FugueDebug, tests) keep the
    /// local PTYs they had: without a server, or with `FUGUE_USE_LOCAL_PTY=1`.
    static var allowsLocalPTY: Bool {
        #if DEBUG
        return localPTYAllowedForTesting ?? true
        #else
        return false
        #endif
    }

    #if DEBUG
    /// Tests set `false` to run the Release policy in a Debug build.
    static var localPTYAllowedForTesting: Bool?
    #endif

    static var isLocalPTYForced: Bool {
        allowsLocalPTY && ProcessInfo.processInfo.environment["FUGUE_USE_LOCAL_PTY"] == "1"
    }

    /// Called on the main queue when a terminal could not open because this Mac's server is not
    /// reachable and local PTYs are not allowed. The app delegate presents what to do.
    static var onUnavailable: (() -> Void)?

    /// The connected server of this Mac. Where local PTYs are not allowed, a missing or lost
    /// server is started (or reconnected to) first; nil when that fails too.
    static func connectedClient() -> FugueServerClient? {
        if let shared, shared.isConnected { return shared }
        guard !allowsLocalPTY else { return nil }
        return bootstrapIfAvailable()
    }

    /// Why no terminal opened, for an error line or an alert.
    static var unavailableMessage: String {
        L("Fugue Server is not running, and Fugue runs terminals only in Fugue Server.")
    }

    static func defaultStateDirectory() -> URL {
        if let active = activeStateDirectory {
            return active
        }
        if let raw = ProcessInfo.processInfo.environment["FUGUE_STATE_DIR"], !raw.isEmpty,
           let resolved = try? FugueStateDirectory.resolve(rawPath: raw, create: true) {
            return resolved
        }
        let path = LocalControlSocket.directory
        try? FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Starts or connects to `fugue-server` when available and not opted out.
    @discardableResult
    static func bootstrapIfAvailable(stateDirectory: URL? = nil, shellIntegrationDir: String? = nil) -> FugueServerClient? {
        if let shellIntegrationDir {
            lastShellIntegrationDir = shellIntegrationDir
        }
        if let stateDirectory {
            activeStateDirectory = stateDirectory
        }
        if let existing = shared, existing.isConnected {
            if let info = try? existing.fetchServerInfo(timeout: 1.0) {
                Task { @MainActor in FugueServerMonitor.shared.updateStatus(.running(info)) }
            }
            return existing
        }
        guard !isLocalPTYForced else { return nil }
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        guard FugueServerClient.resolveServerBinary() != nil else {
            Task { @MainActor in FugueServerMonitor.shared.updateStatus(.unavailable(L("Server binary not found"))) }
            return nil
        }
        let dir = stateDirectory ?? defaultStateDirectory()
        activeStateDirectory = dir
        let client = FugueServerClient(stateDirectory: dir)
        do {
            try client.connectOrLaunch(shellIntegrationDir: shellIntegrationDir ?? lastShellIntegrationDir)
            shared = client
            client.ensureMenuBarHelper()
            if let info = try? client.fetchServerInfo(timeout: 1.5) {
                Task { @MainActor in FugueServerMonitor.shared.updateStatus(.running(info)) }
            }
            return client
        } catch {
            fputs("Fugue: could not connect to fugue-server (\(error.localizedDescription))\(allowsLocalPTY ? "; falling back to local PTY" : "")\n", stderr)
            Task { @MainActor in FugueServerMonitor.shared.updateStatus(.unavailable(error.localizedDescription)) }
            return nil
        }
    }

    /// Gracefully stops the running `fugue-server` and reconnects to a fresh instance. Its
    /// terminals end; a server whose terminals survive a restart is restarted with
    /// `restartKeepingTerminals` instead (`AppDelegate.restartServerKeepingTerminals`).
    @discardableResult
    static func restartServer(stateDirectory: URL? = nil) -> FugueServerClient? {
        let dir = stateDirectory ?? shared?.stateDirectory ?? defaultStateDirectory()
        stopServer()
        Thread.sleep(forTimeInterval: 0.25)
        return bootstrapIfAvailable(stateDirectory: dir, shellIntegrationDir: lastShellIntegrationDir)
    }

    /// Asks the server `client` talks to (and no other) to hand its terminals to the next server
    /// and exit (`server.restart {keep_terminals: true}`), and waits until its process is gone, so
    /// the next one started does not find it still holding the runtime directory. False when it
    /// refused (a terminal it started itself would end), or is still there after `timeout`.
    @discardableResult
    static func restartKeepingTerminals(_ client: FugueServerClient, timeout: TimeInterval = 8) -> Bool {
        let pid = (try? client.fetchServerInfo(timeout: 1.0)).map { Int32(clamping: $0.server_pid) }
        do { try client.requestServerRestartKeepingTerminals() } catch { return false }
        client.disconnect()
        if shared === client { shared = nil }
        guard let pid, pid > 0 else {
            Thread.sleep(forTimeInterval: 0.6)
            return true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while kill(pid, 0) == 0 {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }

    /// Gracefully stops the running `fugue-server` without restarting it.
    static func stopServer() {
        let dir = shared?.stateDirectory ?? defaultStateDirectory()
        if let existing = shared {
            try? existing.requestServerShutdown()
            existing.disconnect()
            shared = nil
        } else {
            let probe = FugueServerClient(stateDirectory: dir)
            if probe.tryConnect() {
                try? probe.requestServerShutdown()
                probe.disconnect()
            }
        }
        // Wait briefly for the socket to close cleanly
        let deadline = Date().addingTimeInterval(2.0)
        let sockPath = dir.appendingPathComponent("server.sock").path
        while Date() < deadline {
            if !FileManager.default.fileExists(atPath: sockPath) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}
