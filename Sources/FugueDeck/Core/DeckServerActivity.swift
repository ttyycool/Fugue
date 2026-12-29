import Foundation
import FugueStatusGlyphs

/// fugue-server's activity of one terminal (`BlockActivity`, server-state design 1.1): the state
/// the server resolves once from the agent's own reports, its screen, its log, app-server reports
/// and client hints, and pushes to every client. Deck renders it as it comes, from Fugue's
/// listing and its event relay (`activity`, `activity_changed`) or from a server Deck reaches
/// itself (`server.state`, `block.activity_changed`).
///
/// Decoding is forgiving, as the protocol asks of clients: an unknown `phase` reads as idle, an
/// unknown `blocked.kind` as a generic wait, an unknown `working.sub` as the agent's own turn.
public struct DeckServerActivity: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Equatable, Sendable {
        case idle, working, blocked, done, error

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Phase(rawValue: raw) ?? .idle
        }

        /// Done, blocked and error ask for the user: unseen, they carry the unseen dot.
        public var isAttention: Bool { self == .done || self == .blocked || self == .error }
    }

    public enum Group: String, Codable, Equatable, Sendable {
        case blocked, failed, working, done
    }

    public struct Working: Codable, Equatable, Sendable {
        public enum Sub: String, Codable, Equatable, Sendable {
            case turn, background_only, pending_prompt, compacting, api_retry

            public init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Sub(rawValue: raw) ?? .turn
            }
        }

        public struct Retry: Codable, Equatable, Sendable {
            public var seconds: Int
            public var attempt: Int
        }

        public var sub: Sub
        public var retry: Retry?
        public var message: String

        public init(sub: Sub, retry: Retry? = nil, message: String = "") {
            self.sub = sub
            self.retry = retry
            self.message = message
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sub = (try? c.decode(Sub.self, forKey: .sub)) ?? .turn
            retry = try? c.decodeIfPresent(Retry.self, forKey: .retry)
            message = (try? c.decodeIfPresent(String.self, forKey: .message)) ?? ""
        }
    }

    public struct Blocked: Codable, Equatable, Sendable {
        /// permission, question, auth, approval, interstitial, session_dialog, other; anything
        /// else is a generic wait.
        public var kind: String
        public var detail: String?
        public var message: String

        public init(kind: String, detail: String? = nil, message: String = "") {
            self.kind = kind
            self.detail = detail
            self.message = message
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = (try? c.decode(String.self, forKey: .kind)) ?? "other"
            detail = try? c.decodeIfPresent(String.self, forKey: .detail)
            message = (try? c.decodeIfPresent(String.self, forKey: .message)) ?? ""
        }
    }

    public struct BackgroundTask: Codable, Equatable, Sendable {
        public var id: String
        /// agent, shell or other.
        public var kind: String
        public var title: String
        public var since_ms: Int64

        public init(id: String, kind: String, title: String, since_ms: Int64) {
            self.id = id
            self.kind = kind
            self.title = title
            self.since_ms = since_ms
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
            kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "other"
            title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
            since_ms = (try? c.decodeIfPresent(Int64.self, forKey: .since_ms)) ?? 0
        }
    }

    public struct Background: Codable, Equatable, Sendable {
        /// alongside, waiting_for_agents or turn_ended.
        public var phase: String
        public var own_turn_over: Bool
        public var agents: Int
        public var shells: Int
        public var other: Int
        public var tasks: [BackgroundTask]

        public init(phase: String, own_turn_over: Bool, agents: Int = 0, shells: Int = 0, other: Int = 0, tasks: [BackgroundTask] = []) {
            self.phase = phase
            self.own_turn_over = own_turn_over
            self.agents = agents
            self.shells = shells
            self.other = other
            self.tasks = tasks
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            phase = (try? c.decodeIfPresent(String.self, forKey: .phase)) ?? "alongside"
            own_turn_over = (try? c.decodeIfPresent(Bool.self, forKey: .own_turn_over)) ?? false
            agents = (try? c.decodeIfPresent(Int.self, forKey: .agents)) ?? 0
            shells = (try? c.decodeIfPresent(Int.self, forKey: .shells)) ?? 0
            other = (try? c.decodeIfPresent(Int.self, forKey: .other)) ?? 0
            tasks = (try? c.decodeIfPresent([BackgroundTask].self, forKey: .tasks)) ?? []
        }
    }

    public struct PendingPrompt: Codable, Equatable, Sendable {
        public var prompt_id: String
        public var sent_at_ms: Int64
        public var client: String
    }

    public var v: Int
    /// +1 on every change of the block's activity: an older one than Deck holds is dropped.
    public var rev: UInt64
    public var agent: String?
    public var phase: Phase
    /// When `phase` began (ms since 1970).
    public var since_ms: Int64
    /// When the answer the agent works on began (ms since 1970), kept until the whole answer is
    /// over: through its output, questions and approvals. nil while it answers nothing, and from a
    /// server older than the field.
    public var answering_since_ms: Int64?
    public var turn: UInt64
    public var working: Working?
    public var blocked: Blocked?
    public var error: String?
    public var background: Background?
    public var prompt_pending: PendingPrompt?
    /// False only while an attention phase has not been shown on any client: the unseen dot.
    public var seen: Bool
    public var group: Group?
    public var source: String
    public var confidence: String
    /// The agent's to-do list, when the server reads one (`activity.todos`); a change of the list
    /// alone is a change of the activity (a new `rev`).
    public var todos: AgentTodoList?

    public init(v: Int = 1, rev: UInt64, agent: String? = nil, phase: Phase, since_ms: Int64,
                answering_since_ms: Int64? = nil, turn: UInt64 = 0,
                working: Working? = nil, blocked: Blocked? = nil, error: String? = nil, background: Background? = nil,
                prompt_pending: PendingPrompt? = nil, seen: Bool = true, group: Group? = nil,
                source: String = "native", confidence: String = "native", todos: AgentTodoList? = nil) {
        self.v = v
        self.rev = rev
        self.agent = agent
        self.phase = phase
        self.since_ms = since_ms
        self.answering_since_ms = answering_since_ms
        self.turn = turn
        self.working = working
        self.blocked = blocked
        self.error = error
        self.background = background
        self.prompt_pending = prompt_pending
        self.seen = seen
        self.group = group
        self.source = source
        self.confidence = confidence
        self.todos = todos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? 1
        rev = (try? c.decodeIfPresent(UInt64.self, forKey: .rev)) ?? 0
        agent = try? c.decodeIfPresent(String.self, forKey: .agent)
        phase = (try? c.decode(Phase.self, forKey: .phase)) ?? .idle
        since_ms = (try? c.decodeIfPresent(Int64.self, forKey: .since_ms)) ?? 0
        answering_since_ms = try? c.decodeIfPresent(Int64.self, forKey: .answering_since_ms)
        turn = (try? c.decodeIfPresent(UInt64.self, forKey: .turn)) ?? 0
        working = try? c.decodeIfPresent(Working.self, forKey: .working)
        blocked = try? c.decodeIfPresent(Blocked.self, forKey: .blocked)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        background = try? c.decodeIfPresent(Background.self, forKey: .background)
        prompt_pending = try? c.decodeIfPresent(PendingPrompt.self, forKey: .prompt_pending)
        seen = (try? c.decodeIfPresent(Bool.self, forKey: .seen)) ?? true
        group = try? c.decodeIfPresent(Group.self, forKey: .group)
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? ""
        confidence = (try? c.decodeIfPresent(String.self, forKey: .confidence)) ?? ""
        todos = try? c.decodeIfPresent(AgentTodoList.self, forKey: .todos)
    }

    // MARK: What Deck shows

    /// The row's state in Deck's own terms (a blocked phase is waiting for the user).
    public var deckState: DeckActivityState {
        switch phase {
        case .idle: return .idle
        case .working: return .working
        case .blocked: return .waiting_for_user
        case .done: return .done
        case .error: return .error
        }
    }

    /// An attention phase no client has shown yet: the row's unseen dot.
    public var isUnread: Bool { phase.isAttention && !seen }

    /// What a `block.mark_seen` is for: this turn's attention phase.
    public var attentionKey: String? { phase.isAttention ? "\(turn)|\(phase.rawValue)" : nil }

    public var since: Date { Date(timeIntervalSince1970: Double(since_ms) / 1000) }
    public var answeringSince: Date? { answering_since_ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    /// The Activity group the server files the block under (its `group`, else its phase's).
    public var activityGroup: DeckActivityGroup? {
        switch group {
        case .blocked?: return .blocked
        case .failed?: return .failed
        case .working?: return .working
        case .done?: return .done
        case nil:
            switch phase {
            case .blocked: return .blocked
            case .error: return .failed
            case .working: return .working
            case .done: return .done
            case .idle: return nil
            }
        }
    }

    public var isCompacting: Bool { phase == .working && working?.sub == .compacting }

    /// Claude retrying a request, as the server read its spinner line.
    public var apiRetry: DeckLocalTrackAReader.APIRetry? {
        guard phase == .working, working?.sub == .api_retry else { return nil }
        return DeckLocalTrackAReader.APIRetry(seconds: working?.retry?.seconds, attempt: working?.retry?.attempt,
                                              maxAttempts: nil, checkNetwork: false)
    }

    /// The work the agent started that runs apart from its own turn, as Deck's views show it.
    public var backgroundWork: DeckBackgroundWork? {
        guard let background else { return nil }
        let phase: DeckBackgroundWork.Phase
        switch background.phase {
        case "waiting_for_agents": phase = .waitingForAgents
        case "turn_ended": phase = .turnEnded
        default: phase = .alongside
        }
        var tasks = background.tasks.map { task in
            DeckBackgroundTask(id: task.id, title: task.title, kind: DeckBackgroundTask.Kind(rawValue: task.kind) ?? .other,
                               updatedAtMs: task.since_ms)
        }
        // Only the counts are known ("2 shells still running"): one unnamed task per count.
        if tasks.isEmpty {
            let title = working?.message ?? ""
            tasks = Array(repeating: DeckBackgroundTask(id: "", title: title, kind: .agent), count: background.agents)
                + Array(repeating: DeckBackgroundTask(id: "", title: title, kind: .shell), count: background.shells)
                + Array(repeating: DeckBackgroundTask(id: "", title: title, kind: .other), count: background.other)
        }
        guard !tasks.isEmpty else { return nil }
        return DeckBackgroundWork(phase: phase, tasks: tasks)
    }

    /// Parses one activity object out of a JSON value (a listing's `activity`, an event's).
    public static func parse(_ value: Any?) -> DeckServerActivity? {
        guard let value, let dict = value as? [String: Any], dict["phase"] != nil,
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(DeckServerActivity.self, from: data)
    }

    /// Of two readings of the same block, the one to keep: a lower `rev` is older and dropped,
    /// unless what Deck holds is older than `staleAfter` (a server restarted, counting from 0).
    public static func newer(_ incoming: DeckServerActivity, than held: DeckServerActivity?, heldAt: Date?,
                             now: Date = Date(), staleAfter: TimeInterval = 10) -> Bool {
        guard let held else { return true }
        if incoming.rev >= held.rev { return true }
        guard let heldAt else { return true }
        return now.timeIntervalSince(heldAt) > staleAfter
    }
}

/// A window's (tab's) activity: the rollup over its blocks (`WindowActivity`).
public struct DeckWindowActivity: Codable, Equatable, Sendable {
    public var phase: DeckServerActivity.Phase
    public var since_ms: Int64
    public var group: DeckServerActivity.Group?
    public var seen: Bool
    /// The block the rollup took its phase from.
    public var block_id_of_best: String?

    public init(phase: DeckServerActivity.Phase, since_ms: Int64, group: DeckServerActivity.Group? = nil, seen: Bool = true,
                block_id_of_best: String? = nil) {
        self.phase = phase
        self.since_ms = since_ms
        self.group = group
        self.seen = seen
        self.block_id_of_best = block_id_of_best
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = (try? c.decode(DeckServerActivity.Phase.self, forKey: .phase)) ?? .idle
        since_ms = (try? c.decodeIfPresent(Int64.self, forKey: .since_ms)) ?? 0
        group = try? c.decodeIfPresent(DeckServerActivity.Group.self, forKey: .group)
        seen = (try? c.decodeIfPresent(Bool.self, forKey: .seen)) ?? true
        block_id_of_best = try? c.decodeIfPresent(String.self, forKey: .block_id_of_best)
    }

    public static func parse(_ value: Any?) -> DeckWindowActivity? {
        guard let dict = value as? [String: Any], dict["phase"] != nil,
              JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(DeckWindowActivity.self, from: data)
    }
}

/// `block.activity_changed`: one block's new activity, its window's rollup, and what it was.
public struct DeckActivityChange: Equatable, Sendable {
    public var blockID: String
    public var sessionID: String
    public var windowID: String
    public var activity: DeckServerActivity
    public var windowActivity: DeckWindowActivity?

    public init(blockID: String, sessionID: String = "", windowID: String = "", activity: DeckServerActivity,
                windowActivity: DeckWindowActivity? = nil) {
        self.blockID = blockID
        self.sessionID = sessionID
        self.windowID = windowID
        self.activity = activity
        self.windowActivity = windowActivity
    }

    /// The payload's fields, nil when it is not one (`{block_id, session_id, window_id, activity,
    /// window_activity, prev}`).
    public static func parse(payload: [String: Any]) -> DeckActivityChange? {
        guard let activity = DeckServerActivity.parse(payload["activity"]),
              let blockID = (payload["fugue_block_id"] as? String) ?? (payload["block_id"] as? String),
              !blockID.isEmpty else { return nil }
        return DeckActivityChange(
            blockID: blockID,
            sessionID: (payload["session_id"] as? String) ?? "",
            windowID: (payload["window_id"] as? String) ?? "",
            activity: activity,
            windowActivity: DeckWindowActivity.parse(payload["window_activity"])
        )
    }

    /// The activity changes one event line of Fugue's control stream carries: Fugue relays the
    /// server's `block.activity_changed` as the block event `activity_changed` of a session event
    /// (`{"type": "session_event", "payload": {"event": {"type": "block_event", "payload":
    /// {"block_id", "name": "activity_changed", "payload": {…}}}}}`). Any object named
    /// `activity_changed` / `block.activity_changed` whose payload has a block and an activity is
    /// taken, so a flatter envelope reads too.
    public static func changes(inEventLine data: Data) -> [DeckActivityChange] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var out: [DeckActivityChange] = []
        func names(_ dict: [String: Any]) -> Bool {
            for key in ["type", "name", "event"] {
                if let name = dict[key] as? String, name == "activity_changed" || name == "block.activity_changed" { return true }
            }
            return false
        }
        func walk(_ value: Any, depth: Int) {
            guard depth < 6 else { return }
            if let dict = value as? [String: Any] {
                if names(dict), let payload = dict["payload"] as? [String: Any], var change = parse(payload: payload) {
                    // Fugue's block event names the block by Fugue's own id beside the payload,
                    // which is the server's verbatim (its ids are the server's).
                    if let fugueID = dict["block_id"] as? String, !fugueID.isEmpty, payload["fugue_block_id"] == nil {
                        change.blockID = fugueID
                    }
                    out.append(change)
                    return
                }
                for child in dict.values { walk(child, depth: depth + 1) }
            } else if let list = value as? [Any] {
                for child in list { walk(child, depth: depth + 1) }
            }
        }
        walk(obj, depth: 0)
        return out
    }
}

/// The `features` a fugue-server lists (`server.version`), as Deck uses them.
public enum DeckServerFeature {
    /// The server resolves and publishes `activity` for every block.
    public static let activity = "activity.v1"
    /// `block.prompt_sent` holds a block working until its agent takes the prompt.
    public static let promptSent = "activity.prompt_sent"
    /// `block.report_activity`: app-server threads linked to a tab, with a lease.
    public static let report = "activity.report"
    /// `block.acknowledge`.
    public static let acknowledge = "activity.ack"
    /// `block.interrupted`.
    public static let interrupt = "activity.interrupt"
    /// The agent's to-do list in `activity.todos`, and `block.todos` for its history.
    public static let todos = agentTodosFeature
}
