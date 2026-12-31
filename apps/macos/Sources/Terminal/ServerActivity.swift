import Foundation
import FugueConfigurationValue
import FugueStatusGlyphs

// MARK: - fugue-server activity (`activity.v1`)
//
// fugue-server resolves one activity per terminal (block) and one rollup per window (tab) and
// pushes them to every client (server-state design, Part 1 and 4.1). Fugue renders them: the tab
// row, the sidebar, horizontal tabs, Activity, the unseen dots and the alerts all read the
// server's `BlockActivity`. A server that predates it sends none; panes on such a server keep the
// legacy path (Fugue's own fold of the raw records, its Cursor screen probe, local seen keys).

/// The server's `features` entry for the activity this file renders.
let serverActivityFeature = "activity.v1"

/// `BlockActivity` as fugue-server sends it. Unknown values are tolerated: an unknown `phase`
/// reads as idle, an unknown `blocked.kind` as a generic wait. `raw` keeps the server's JSON so
/// the control API can relay it verbatim to Fugue Agents.
struct ServerBlockActivityDTO: Codable, Equatable, Sendable {
    struct Working: Codable, Equatable, Sendable {
        var sub: String
        var message: String?
    }
    struct Blocked: Codable, Equatable, Sendable {
        var kind: String
        var detail: String?
        var message: String?
    }
    struct Background: Codable, Equatable, Sendable {
        var phase: String
        var own_turn_over: Bool?
        var agents: UInt32?
        var shells: UInt32?
        var other: UInt32?
    }

    var v: UInt32
    var rev: UInt64
    var agent: String?
    var phase: String
    var since_ms: Int64
    var turn: UInt64
    var working: Working?
    var blocked: Blocked?
    var error: String?
    var background: Background?
    var seen: Bool
    var group: String?
    var source: String?
    /// The agent's to-do list, when the server reads one (`activity.todos`).
    var todos: AgentTodoList?
    /// The server's JSON, relayed verbatim (`activity` in the control API listing).
    var raw: ConfigurationValue

    private enum CodingKeys: String, CodingKey {
        case v, rev, agent, phase, since_ms, turn, working, blocked, error, background, seen, group, source, todos
    }

    init(from decoder: Decoder) throws {
        raw = try ConfigurationValue(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(UInt32.self, forKey: .v) ?? 1
        rev = try c.decodeIfPresent(UInt64.self, forKey: .rev) ?? 0
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "idle"
        since_ms = try c.decodeIfPresent(Int64.self, forKey: .since_ms) ?? 0
        turn = try c.decodeIfPresent(UInt64.self, forKey: .turn) ?? 0
        working = try? c.decodeIfPresent(Working.self, forKey: .working)
        blocked = try? c.decodeIfPresent(Blocked.self, forKey: .blocked)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        background = try? c.decodeIfPresent(Background.self, forKey: .background)
        seen = try c.decodeIfPresent(Bool.self, forKey: .seen) ?? true
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        todos = try? c.decodeIfPresent(AgentTodoList.self, forKey: .todos)
    }

    func encode(to encoder: Encoder) throws { try raw.encode(to: encoder) }

    /// A value built here (tests, fixtures): `raw` is what the server would have sent.
    static func make(
        rev: UInt64, phase: String, sinceMs: Int64 = 1_700_000_000_000, turn: UInt64 = 1, agent: String? = "claude",
        seen: Bool = true, workingSub: String? = nil, message: String = "", blockedKind: String? = nil,
        error: String? = nil, background: String? = nil, todos: [String: Any]? = nil
    ) -> ServerBlockActivityDTO {
        var object: [String: Any] = [
            "v": 1, "rev": rev, "phase": phase, "since_ms": sinceMs, "turn": turn, "seen": seen,
            "source": "native", "confidence": "native"
        ]
        if let agent { object["agent"] = agent }
        if let group = ["blocked": "blocked", "error": "failed", "working": "working", "done": "done"][phase] {
            object["group"] = group
        }
        if phase == "working" { object["working"] = ["sub": workingSub ?? "turn", "message": message] }
        if phase == "blocked" { object["blocked"] = ["kind": blockedKind ?? "permission", "message": message] }
        if phase == "error", let error { object["error"] = error }
        if let background {
            object["background"] = ["phase": background, "own_turn_over": background != "alongside",
                                    "agents": 1, "shells": 0, "other": 0, "tasks": []] as [String: Any]
        }
        if let todos { object["todos"] = todos }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(ServerBlockActivityDTO.self, from: data)
    }

    /// The program-status state of `phase` (0 idle, 1 working, 2 done, 3 blocked, 4 error);
    /// unknown phases are idle.
    var state: Int { ["working": 1, "done": 2, "blocked": 3, "error": 4][phase] ?? 0 }
    var isAttention: Bool { state >= 2 }
    /// Done, blocked or error that no client has shown yet: the unseen dot.
    var isUnread: Bool { isAttention && !seen }
    /// The canonical Activity order (D3): blocked, error, working, done; idle last.
    var groupRank: Int { [3: 0, 4: 1, 1: 2, 2: 3][state] ?? 4 }
    /// The attention instance `mark_seen` clears: a new turn's done, or the next question, is new.
    var attentionKey: String { "\(turn)|\(phase)" }
    var since: Date { Date(timeIntervalSince1970: Double(since_ms) / 1000) }

    /// The program-status kind of a blocked phase (1 permission, 2 question, 3 auth, 0 otherwise).
    var blockedKindCode: Int {
        guard state == 3, let kind = blocked?.kind else { return 0 }
        return ["permission": 1, "approval": 1, "question": 2, "auth": 3][kind] ?? 0
    }

    var message: String {
        switch state {
        case 1: return working?.message ?? ""
        case 3: return blocked?.message ?? ""
        case 4: return error ?? ""
        default: return ""
        }
    }

    /// What the working dots stand for while only background work keeps the block working.
    var backgroundPhase: BackgroundWorkPhase? {
        guard state == 1, let background else { return nil }
        switch background.phase {
        case "waiting_for_agents": return .waitingForAgents
        case "turn_ended": return .turnEnded
        case "alongside": return .alongside
        default: return nil
        }
    }
}

/// `WindowActivity`: a window's (tab's) rollup over its blocks, as the server sends it.
struct ServerWindowActivityDTO: Codable, Equatable, Sendable {
    var phase: String
    var since_ms: Int64
    var group: String?
    var seen: Bool
    var block_id_of_best: String?
    var raw: ConfigurationValue

    private enum CodingKeys: String, CodingKey { case phase, since_ms, group, seen, block_id_of_best }

    init(from decoder: Decoder) throws {
        raw = try ConfigurationValue(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "idle"
        since_ms = try c.decodeIfPresent(Int64.self, forKey: .since_ms) ?? 0
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        seen = try c.decodeIfPresent(Bool.self, forKey: .seen) ?? true
        block_id_of_best = try? c.decodeIfPresent(String.self, forKey: .block_id_of_best)
    }

    func encode(to encoder: Encoder) throws { try raw.encode(to: encoder) }
}

/// The payload of the server's `block.activity_changed` event.
struct ServerActivityChangedDTO: Decodable {
    struct Prev: Decodable, Equatable {
        var phase: String
        var since_ms: Int64
        var turn: UInt64
    }
    var block_id: String
    var session_id: String
    var window_id: String
    var activity: ServerBlockActivityDTO
    var window_activity: ServerWindowActivityDTO?
    var prev: Prev
}

extension ConfigurationValue {
    /// JSON values for `JSONSerialization`, with whole numbers as integers (the server's ids,
    /// revisions and millisecond times are integers).
    var relayJSON: Any {
        switch self {
        case .null: return NSNull()
        case .string(let value): return value
        case .number(let value):
            if value.rounded() == value, abs(value) < 9.0e15 { return Int(value) }
            return value
        case .bool(let value): return value
        case .array(let values): return values.map(\.relayJSON)
        case .object(let values): return values.mapValues(\.relayJSON)
        }
    }
}

extension ServerBlockActivityDTO {
    /// The activity as JSON values, verbatim from the server.
    var relayJSON: Any { raw.relayJSON }
}

extension ServerWindowActivityDTO {
    var relayJSON: Any { raw.relayJSON }
}

/// The rollup the server computes for a window (`fugue_agents::rollup`, D2/D3), over the panes Fugue
/// shows in one tab: the best block by group order (blocked, error, working, done, none), then an
/// agent block over a shell, then the newest `since`; ties keep layout order. Fugue folds it
/// itself from each block's (revision-ordered) activity, so a tab never lags its own panes, and
/// so the user's per-state Activity preferences can filter it.
enum ServerActivityRollup {
    struct Result {
        let pane: TerminalPane
        let activity: ServerBlockActivityDTO
        /// Some block in the tab is unread.
        let unread: Bool
    }

    static func best(_ panes: [TerminalPane], include: (Int) -> Bool = { _ in true }) -> Result? {
        let candidates = panes.enumerated().compactMap { index, pane -> (Int, TerminalPane, ServerBlockActivityDTO)? in
            guard !pane.isClosed, let activity = pane.serverActivity else { return nil }
            return (index, pane, activity)
        }
        let unread = candidates.contains { $0.2.isUnread && include($0.2.state) }
        let ranked = candidates.filter { include($0.2.state) }.min { lhs, rhs in
            let l = (lhs.2.groupRank, lhs.2.agent == nil ? 1 : 0, -lhs.2.since_ms, lhs.0)
            let r = (rhs.2.groupRank, rhs.2.agent == nil ? 1 : 0, -rhs.2.since_ms, rhs.0)
            return l < r
        }
        guard let ranked else { return nil }
        return Result(pane: ranked.1, activity: ranked.2, unread: unread)
    }
}
