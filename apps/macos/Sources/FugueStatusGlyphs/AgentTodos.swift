import Foundation

// MARK: - An agent's to-do list (`activity.todos`)
//
// fugue-server reads each agent's to-do list (Claude Code's TodoWrite and task tools, Codex's and
// TRAE's update_plan, Cursor's TodoWrite) and publishes it in the block's activity
// (`BlockActivity.todos`, feature `activity.todos`); `block.todos` adds the history of its items'
// status changes. Fugue and Fugue Agents both decode and present it with these types, so the two
// apps count, order and hide a list the same way.
//
// Decoding is forgiving, as the protocol asks of clients: an unknown status reads as pending, a
// missing field takes its empty value.

/// The server's `features` entry for the to-do list.
public let agentTodosFeature = "activity.todos"

public enum AgentTodoStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case pending
    case in_progress
    case completed
    case cancelled

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = AgentTodoStatus(rawValue: raw) ?? .pending
    }

    /// The SF Symbol both apps draw for the status (the glyph's shape: a filled check, a half
    /// circle, an empty circle, a struck one).
    public var symbolName: String {
        switch self {
        case .completed: return "checkmark.circle.fill"
        case .in_progress: return "circle.lefthalf.filled"
        case .pending: return "circle"
        case .cancelled: return "minus.circle"
        }
    }

    /// A short Chinese word for the status (Deck's history and accessibility).
    public var label: String {
        switch self {
        case .completed: return "完成"
        case .in_progress: return "进行中"
        case .pending: return "待做"
        case .cancelled: return "取消"
        }
    }
}

public struct AgentTodoItem: Codable, Equatable, Sendable {
    /// The agent's own id (Cursor's, a Claude Code task's number); nil when the text names it.
    public var id: String?
    public var text: String
    /// What the agent shows while it works on the item ("Running tests").
    public var active_text: String?
    public var status: AgentTodoStatus
    /// When the item reached `status` (ms since 1970).
    public var since_ms: Int64

    public init(id: String? = nil, text: String, active_text: String? = nil, status: AgentTodoStatus, since_ms: Int64 = 0) {
        self.id = id
        self.text = text
        self.active_text = active_text
        self.status = status
        self.since_ms = since_ms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        active_text = try? c.decodeIfPresent(String.self, forKey: .active_text)
        status = (try? c.decodeIfPresent(AgentTodoStatus.self, forKey: .status)) ?? .pending
        since_ms = (try? c.decodeIfPresent(Int64.self, forKey: .since_ms)) ?? 0
    }

    /// What a list shows for the item: its active text while it is worked on, else its text.
    public var shownText: String {
        if status == .in_progress, let active = active_text?.trimmingCharacters(in: .whitespacesAndNewlines), !active.isEmpty {
            return active
        }
        return text
    }
}

public struct AgentTodoList: Codable, Equatable, Sendable {
    public var items: [AgentTodoItem]
    /// Items completed.
    public var done: Int
    /// Items not cancelled: progress is `done`/`total`.
    public var total: Int
    /// The item worked on now (its active text, else its text).
    public var current: String?
    /// What the agent said about its latest update (Codex's `explanation`).
    public var explanation: String?
    public var updated_ms: Int64
    /// claude_todowrite, claude_tasks, codex_plan, cursor_todos, or another reader's id.
    public var source: String
    /// The block's activity `turn` when the list last changed.
    public var turn: UInt64
    /// +1 on every change of the list.
    public var rev: UInt64

    public init(items: [AgentTodoItem], done: Int? = nil, total: Int? = nil, current: String? = nil, explanation: String? = nil,
                updated_ms: Int64 = 0, source: String = "claude_todowrite", turn: UInt64 = 0, rev: UInt64 = 1) {
        self.items = items
        self.done = done ?? items.filter { $0.status == .completed }.count
        self.total = total ?? items.filter { $0.status != .cancelled }.count
        self.current = current ?? items.first { $0.status == .in_progress }?.shownText
        self.explanation = explanation
        self.updated_ms = updated_ms
        self.source = source
        self.turn = turn
        self.rev = rev
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = (try? c.decodeIfPresent([AgentTodoItem].self, forKey: .items)) ?? []
        // The server counts; a list without counts is counted here.
        done = (try? c.decodeIfPresent(Int.self, forKey: .done)) ?? items.filter { $0.status == .completed }.count
        total = (try? c.decodeIfPresent(Int.self, forKey: .total)) ?? items.filter { $0.status != .cancelled }.count
        current = try? c.decodeIfPresent(String.self, forKey: .current)
        explanation = try? c.decodeIfPresent(String.self, forKey: .explanation)
        updated_ms = (try? c.decodeIfPresent(Int64.self, forKey: .updated_ms)) ?? 0
        source = (try? c.decodeIfPresent(String.self, forKey: .source)) ?? ""
        turn = (try? c.decodeIfPresent(UInt64.self, forKey: .turn)) ?? 0
        rev = (try? c.decodeIfPresent(UInt64.self, forKey: .rev)) ?? 0
    }

    /// Parses a list out of a JSON value (an activity's `todos`); nil when it is not one.
    public static func parse(_ value: Any?) -> AgentTodoList? {
        guard let dict = value as? [String: Any], dict["items"] != nil, JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(AgentTodoList.self, from: data)
    }

    // MARK: What a list shows

    /// The items a list shows, in the agent's order: a cancelled item is left out (it does not
    /// count toward the progress either).
    public var shownItems: [AgentTodoItem] { items.filter { $0.status != .cancelled } }

    public var cancelledCount: Int { items.count - shownItems.count }

    /// Every item that counts is done.
    public var isComplete: Bool { total > 0 && done >= total }

    /// "3/7".
    public var progressText: String { "\(done)/\(total)" }

    /// How far the list has got, 0…1.
    public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    /// What a one-line summary names: the item worked on (its active text), else the next one to
    /// do, else (all done) nothing.
    public var headline: String? {
        if let current, !current.isEmpty { return current }
        if let working = shownItems.first(where: { $0.status == .in_progress }) { return working.shownText }
        return shownItems.first { $0.status == .pending }?.text
    }

    /// The progress a tab row shows beside its working dots ("3/7"): only for a list with items
    /// left to do.
    public var rowProgressText: String? {
        total > 0 && !isComplete ? progressText : nil
    }

    /// At most `limit` items for a compact list (Fugue's hover card): completed items at the
    /// top are left out first, so the item worked on stays in view. `skippedDone` counts them
    /// (all completed); `more` counts the items left out below.
    public func window(limit: Int) -> (skippedDone: Int, items: [AgentTodoItem], more: Int) {
        let shown = shownItems
        guard shown.count > limit, limit > 0 else { return (0, shown, 0) }
        let firstOpen = shown.firstIndex { $0.status != .completed } ?? shown.count
        // One completed item stays above the current one, for context.
        let start = max(0, min(firstOpen - 1, shown.count - limit))
        // A line for the skipped done items takes one of the rows.
        let room = start > 0 ? limit - 1 : limit
        let slice = Array(shown[start..<min(shown.count, start + room)])
        return (start, slice, shown.count - start - slice.count)
    }
}

/// One change of an item's status (`block.todos` history).
public struct AgentTodoChange: Codable, Equatable, Sendable {
    public var at_ms: Int64
    public var id: String?
    public var text: String
    /// nil: the item is new.
    public var from: AgentTodoStatus?
    /// nil: the agent removed the item.
    public var to: AgentTodoStatus?
    public var turn: UInt64

    public init(at_ms: Int64, id: String? = nil, text: String, from: AgentTodoStatus?, to: AgentTodoStatus?, turn: UInt64 = 0) {
        self.at_ms = at_ms
        self.id = id
        self.text = text
        self.from = from
        self.to = to
        self.turn = turn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at_ms = (try? c.decodeIfPresent(Int64.self, forKey: .at_ms)) ?? 0
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        from = try? c.decodeIfPresent(AgentTodoStatus.self, forKey: .from)
        to = try? c.decodeIfPresent(AgentTodoStatus.self, forKey: .to)
        turn = (try? c.decodeIfPresent(UInt64.self, forKey: .turn)) ?? 0
    }

    /// What happened, in a word: 新增, 完成, 开始, 取消, 移除, 重新打开.
    public var summary: String {
        switch (from, to) {
        case (nil, _?): return "新增"
        case (_, nil): return "移除"
        case (_, .completed?): return "完成"
        case (_, .in_progress?): return "开始"
        case (_, .cancelled?): return "取消"
        case (_, .pending?): return "重新打开"
        }
    }
}

/// `block.todos {block_id}`: the list and this session's status changes, oldest first.
public struct AgentTodosResult: Codable, Equatable, Sendable {
    public var block_id: String
    public var agent: String?
    /// Whether the server reads a list for the block's agent at all.
    public var supported: Bool
    public var todos: AgentTodoList?
    public var history: [AgentTodoChange]

    public init(block_id: String, agent: String? = nil, supported: Bool, todos: AgentTodoList? = nil, history: [AgentTodoChange] = []) {
        self.block_id = block_id
        self.agent = agent
        self.supported = supported
        self.todos = todos
        self.history = history
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        block_id = (try? c.decodeIfPresent(String.self, forKey: .block_id)) ?? ""
        agent = try? c.decodeIfPresent(String.self, forKey: .agent)
        supported = (try? c.decodeIfPresent(Bool.self, forKey: .supported)) ?? false
        todos = try? c.decodeIfPresent(AgentTodoList.self, forKey: .todos)
        history = (try? c.decodeIfPresent([AgentTodoChange].self, forKey: .history)) ?? []
    }

    public static func parse(_ value: Any?) -> AgentTodosResult? {
        guard let dict = value as? [String: Any], JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(AgentTodosResult.self, from: data)
    }
}

// MARK: - The card above a composer

/// When a list shows above Deck's composer, and folded or not. Pure, so both the view and the
/// tests read the same rules.
public enum AgentTodoCardRule {
    public enum Visibility: Equatable, Sendable {
        /// No list, or nothing in it to show.
        case hidden
        /// Items left to do.
        case open
        /// Every item done, in the turn that finished it: "全部完成" until the next turn starts.
        case allDone
    }

    /// A list longer than this starts folded to its one-line progress.
    public static let foldAbove = 5

    /// `blockTurn` is the activity turn of the block the list belongs to now. A finished list
    /// shows for the rest of the turn that finished it, then goes once the next turn starts.
    public static func visibility(_ list: AgentTodoList?, blockTurn: UInt64) -> Visibility {
        guard let list, !list.shownItems.isEmpty else { return .hidden }
        if list.isComplete { return blockTurn > list.turn ? .hidden : .allDone }
        return .open
    }

    /// Whether the card starts folded: a long list, a finished one, one left from an earlier
    /// turn, or while another card (a question, an approval, a side question) needs the room.
    /// The user's own choice (`userExpanded`) wins.
    public static func folded(_ list: AgentTodoList, blockTurn: UInt64, crowded: Bool, userExpanded: Bool?) -> Bool {
        if let userExpanded { return !userExpanded }
        if crowded || list.isComplete { return true }
        if blockTurn > list.turn { return true }
        return list.shownItems.count > foldAbove
    }
}
