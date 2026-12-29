import Foundation
import FugueStatusGlyphs

/// A terminal row's agent's to-do list, as fugue-server publishes it (`activity.todos`), with the
/// turn of the terminal it belongs to (a finished list shows until that terminal's next turn).
public struct DeckRowTodos: Equatable, Sendable {
    public var list: AgentTodoList
    /// The terminal whose activity carries the list (`block.todos` asks it for the history).
    public var blockID: String
    /// That terminal's activity turn now.
    public var blockTurn: UInt64

    public init(list: AgentTodoList, blockID: String, blockTurn: UInt64) {
        self.list = list
        self.blockID = blockID
        self.blockTurn = blockTurn
    }

    public var visibility: AgentTodoCardRule.Visibility { AgentTodoCardRule.visibility(list, blockTurn: blockTurn) }

    /// "3/7" for the row's sidebar and Activity lines, while items are left to do.
    public var rowProgressText: String? { list.rowProgressText }
}

/// The agents' to-do lists fugue-server reads from their own logs (`activity.todos`): the card
/// docked above the composer, the "3/7" beside a row's working dots, and the history of status
/// changes (`block.todos`). A host whose server does not read lists sends none, and nothing shows.
extension DeckStore {
    /// Takes every listed terminal's activity Deck does not hold yet (the row's own one is taken
    /// by `takeServerActivity`), so a list carried by another terminal of a split tab is found
    /// too, then gives each row its list.
    func refreshServerTodos(hostID: String, sessions: [DeckSessionSnapshot]) {
        for sess in sessions {
            for win in sess.windows {
                for blk in win.blocks {
                    guard let listed = blk.activity else { continue }
                    let held = heldServerActivity[blk.block_id]
                    if held?.activity != listed, DeckServerActivity.newer(listed, than: held?.activity, heldAt: held?.at) {
                        heldServerActivity[blk.block_id] = (listed, Date())
                    }
                }
            }
        }
        var next: [String: DeckRowTodos] = [:]
        for (key, row) in serverActivityRows {
            if let todos = rowTodos(row) { next[key] = todos }
        }
        setIfChanged(\.serverTodosByKey, next)
    }

    /// An activity change of one of the row's terminals: the row's list follows it.
    func noteServerTodosChange(key: String, row: DeckServerActivityRow) {
        let todos = rowTodos(row)
        if serverTodosByKey[key] != todos {
            if let todos { serverTodosByKey[key] = todos } else { serverTodosByKey.removeValue(forKey: key) }
        }
    }

    /// The list of the row's agent: the row's own terminal's, else the first other terminal of
    /// the tab that carries one.
    func rowTodos(_ row: DeckServerActivityRow) -> DeckRowTodos? {
        // The row's own terminal first, then the others in order (without building the list).
        func todos(_ blockID: String) -> DeckRowTodos? {
            guard let activity = heldServerActivity[blockID]?.activity, let list = activity.todos,
                  !list.shownItems.isEmpty else { return nil }
            return DeckRowTodos(list: list, blockID: blockID, blockTurn: activity.turn)
        }
        if let own = todos(row.blockID) { return own }
        for blockID in row.blockIDs where blockID != row.blockID {
            if let found = todos(blockID) { return found }
        }
        return nil
    }

    /// The selected terminal tab's list, while the card shows it (`AgentTodoCardRule`).
    public var activeTodos: DeckRowTodos? {
        guard hasActiveThread, !isActiveThreadAppServer, let key = activeThreadKey,
              let todos = serverTodosByKey[key], todos.visibility != .hidden else { return nil }
        return todos
    }

    /// "3/7" for a row whose agent's list has items left; nil otherwise.
    public func todoProgressText(forThreadKey key: String) -> String? {
        serverTodosByKey[key]?.rowProgressText
    }

    /// Whether the card of the selected tab is folded to its one-line progress now. `crowded`:
    /// another card above the composer (a question, an approval, a side question) needs the room.
    public func todoCardFolded(_ todos: DeckRowTodos, crowded: Bool) -> Bool {
        AgentTodoCardRule.folded(todos.list, blockTurn: todos.blockTurn, crowded: crowded,
                                 userExpanded: activeThreadKey.flatMap { todoCardExpandedByKey[$0] })
    }

    /// The user unfolds or folds the selected tab's card; the choice holds for that tab.
    public func setTodoCardExpanded(_ expanded: Bool) {
        guard let key = activeThreadKey else { return }
        todoCardExpandedByKey[key] = expanded
    }

    /// The selected tab's list with the history of its items' status changes this session, from
    /// the server that runs the terminal (`block.todos`).
    public func fetchActiveTodoHistory() async throws -> AgentTodosResult {
        guard let todos = activeTodos else { throw DeckTerminalError.invalidResponse("这个标签页没有待办") }
        let result = try await serverActivityCall(blockID: todos.blockID, method: "todos")
        guard let decoded = AgentTodosResult.parse(result) else {
            throw DeckTerminalError.invalidResponse("读不到待办的变更记录")
        }
        return decoded
    }
}
