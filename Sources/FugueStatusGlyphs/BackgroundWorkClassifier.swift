import Foundation

/// What an agent has running apart from its own turn, read from a terminal's program status
/// records. Fugue's tab rows and Fugue Agents' rows both classify with this, so the same records
/// read the same way in both apps. Every case shows the working dots in both apps' rows; the
/// phase says what the dots stand for (accessibility labels, tooltips, Deck's strip and pill).
///
/// Claude Code's three cases, as it reports them (seen live on 2026-12-06/07, Claude Code 2.1.337):
///
/// - `alongside`: the agent works, and work it started runs beside it. Main record `working`
///   with the current action as its message.
/// - `waitingForAgents`: its own reply is done, and it waits for background subagents to finish
///   ("✻ Waiting for 8 background agents to finish" on the screen). Main record `working` with
///   no message; one `working` record per subagent and per shell.
/// - `turnEnded`: the turn is over and work goes on. Main record `working`, message
///   "1 shell still running" / "2 background agents still running". Once the user has sent a
///   prompt while shells run, it is `done` instead (`idle` after `/clear`) beside theirs
///   (2.1.354), and gone once the user has dismissed that.
public enum BackgroundWorkPhase: String, Equatable, Sendable {
    case alongside
    case waitingForAgents
    case turnEnded
}

public enum BackgroundTaskKind: String, Equatable, Sendable {
    case agent
    case shell
    case other
}

/// The fields of one program status record the classification reads. `app` is the record's
/// effective app (its own, or inherited from its nearest ancestor), as Fugue resolves it and as
/// Fugue's control socket hands it to Deck.
public struct BackgroundStatusRecord: Equatable, Sendable {
    public var id: String
    public var state: Int
    public var app: String
    public var message: String
    public var title: String
    public var updatedAtMs: Int64

    public init(id: String, state: Int, app: String, message: String, title: String = "", updatedAtMs: Int64 = 0) {
        self.id = id
        self.state = state
        self.app = app
        self.message = message
        self.title = title
        self.updatedAtMs = updatedAtMs
    }
}

/// One background task as the classification found it.
public struct BackgroundTaskRecord: Equatable, Sendable {
    /// Claude Code's task id; empty when only a count is known ("2 shells still running").
    public var id: String
    public var title: String
    public var kind: BackgroundTaskKind
    public var updatedAtMs: Int64

    public init(id: String, title: String, kind: BackgroundTaskKind, updatedAtMs: Int64) {
        self.id = id
        self.title = title
        self.kind = kind
        self.updatedAtMs = updatedAtMs
    }
}

public enum BackgroundWorkClassifier {
    /// The main record (`""`) says only background work keeps it `working` ("1 shell still running").
    public static func isBackgroundOnly(state: Int, message: String) -> Bool {
        state == 1 && message.lowercased().contains("still running")
    }

    /// Claude Code's task id prefixes (`local_agent` "a", `local_bash` "b", …).
    public static func kind(ofTaskID id: String, app: String) -> BackgroundTaskKind {
        guard app.lowercased().contains("claude"), let first = id.first else { return .other }
        switch first {
        case "a": return .agent
        case "b": return .shell
        default: return .other
        }
    }

    /// The phase and the tasks (subagents first, then shells, then the rest; oldest first within
    /// each), nil when nothing runs apart from the agent's own turn.
    public static func classify(_ records: [String: BackgroundStatusRecord]) -> (phase: BackgroundWorkPhase, tasks: [BackgroundTaskRecord])? {
        let main = records[""]
        let atRest = main.map { $0.state == 0 || $0.state == 2 } ?? true
        guard atRest || main?.state == 1 else { return nil }
        var tasks = records
            .filter { !$0.key.isEmpty && $0.value.state == 1 && (main == nil || $0.value.app == main?.app) }
            .map { id, record in
                BackgroundTaskRecord(
                    id: id,
                    title: record.title.isEmpty ? record.message : record.title,
                    kind: kind(ofTaskID: id, app: record.app),
                    updatedAtMs: record.updatedAtMs
                )
            }
        let order: [BackgroundTaskKind: Int] = [.agent: 0, .shell: 1, .other: 2]
        tasks.sort { (order[$0.kind]!, $0.updatedAtMs, $0.id) < (order[$1.kind]!, $1.updatedAtMs, $1.id) }

        guard !atRest, let main else {
            // Only shells: a subagent is part of the turn, and of other work nothing is known.
            return tasks.isEmpty || tasks.contains { $0.kind != .shell } ? nil : (.turnEnded, tasks)
        }
        if isBackgroundOnly(state: main.state, message: main.message) {
            if tasks.isEmpty {
                // Only the count is known ("2 background agents still running").
                let low = main.message.lowercased()
                let kind: BackgroundTaskKind = low.contains("agent") ? .agent : (low.contains("shell") ? .shell : .other)
                tasks = [BackgroundTaskRecord(id: "", title: main.message, kind: kind, updatedAtMs: main.updatedAtMs)]
            }
            return (.turnEnded, tasks)
        }
        guard !tasks.isEmpty else { return nil }
        let ownMessage = main.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if ownMessage.isEmpty && tasks.contains(where: { $0.kind == .agent }) {
            return (.waitingForAgents, tasks)
        }
        return (.alongside, tasks)
    }

    /// The phase when the agent's own turn is over or on hold while work it started runs
    /// (`waitingForAgents`, `turnEnded`); nil while it works (`alongside`) or nothing runs. Rows
    /// still show the working dots then: this only says what they stand for.
    public static func restingPhase(_ records: [String: BackgroundStatusRecord]) -> BackgroundWorkPhase? {
        guard let found = classify(records), found.phase != .alongside else { return nil }
        return found.phase
    }
}
