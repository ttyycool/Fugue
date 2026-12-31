import Foundation
import FugueStatusGlyphs

/// One piece of work an agent started that runs apart from its own turn: a background subagent,
/// a background shell or Monitor, another kind of task. Claude Code reports each as a program
/// status record of its own, keyed by its task id.
public struct DeckBackgroundTask: Equatable, Sendable, Identifiable {
    public enum Kind: String, Equatable, Sendable {
        case agent
        case shell
        case other
    }

    /// Claude Code's task id ("a04b8b6ac2e4becff" for a subagent, "bdcloxsg2" for a shell);
    /// empty when only a count is known ("2 shells still running").
    public var id: String
    public var title: String
    public var kind: Kind
    public var updatedAtMs: Int64
    /// How deep under the subagents that started it this task is listed: 0 at the top level, 1
    /// for a subagent's own subagent, and so on (`DeckBackgroundWork.nested(parentOf:)`).
    public var depth: Int

    public init(id: String, title: String, kind: Kind, updatedAtMs: Int64 = 0, depth: Int = 0) {
        self.id = id
        self.title = title
        self.kind = kind
        self.updatedAtMs = updatedAtMs
        self.depth = depth
    }

    /// A subagent whose own log can be opened (its id names `subagents/agent-<id>.jsonl`).
    public var isOpenableAgent: Bool {
        kind == .agent && DeckBackgroundWork.isSafeAgentID(id)
    }
}

/// What an agent has running apart from its own turn, and how that relates to the turn. Claude
/// Code's three cases, as it reports them in its program status (seen live on 2026-12-06/07,
/// Claude Code 2.1.337):
///
/// - `alongside`: the agent works, and work it started runs beside it. Main record `working`
///   with the current action as its message.
/// - `waitingForAgents`: its own reply is done, and it waits for background subagents to finish
///   before it goes on ("✻ Waiting for 8 background agents to finish" on the screen). Main record
///   `working` with no message; one `working` record per subagent and per shell. The log's last
///   main-chain records are the reply (`end_turn`) and `turn_duration`.
/// - `turnEnded`: the turn is over and work goes on. Main record `working`, message
///   "1 shell still running" / "2 background agents still running"; or `done`, `idle` or none
///   beside the shells' (`BackgroundWorkClassifier`).
public struct DeckBackgroundWork: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case alongside
        case waitingForAgents
        case turnEnded
    }

    public var phase: Phase
    /// Subagents first, then shells, then the rest; oldest first within each.
    public var tasks: [DeckBackgroundTask]

    public init(phase: Phase, tasks: [DeckBackgroundTask]) {
        self.phase = phase
        self.tasks = tasks
    }

    public var agents: [DeckBackgroundTask] { tasks.filter { $0.kind == .agent } }
    public var agentCount: Int { tasks.reduce(0) { $0 + ($1.kind == .agent ? 1 : 0) } }
    public var shellCount: Int { tasks.reduce(0) { $0 + ($1.kind == .shell ? 1 : 0) } }
    public var otherCount: Int { tasks.count - agentCount - shellCount }

    /// "1 个 agent、2 个 shell".
    public var countsLabel: String {
        var parts: [String] = []
        if agentCount > 0 { parts.append("\(agentCount) 个 agent") }
        if shellCount > 0 { parts.append("\(shellCount) 个 shell") }
        if otherCount > 0 { parts.append("\(otherCount) 个任务") }
        return parts.joined(separator: "、")
    }

    /// The state in a few words, for the conversation's strip, the header and the sidebar.
    public var summary: String {
        switch phase {
        case .waitingForAgents:
            let rest = tasks.count - agentCount
            return "等待 \(agentCount) 个后台 agent 完成" + (rest > 0 ? "（另有 \(rest) 个后台任务）" : "")
        case .turnEnded:
            return "本轮已结束 · 后台 \(countsLabel) 运行中"
        case .alongside:
            return "后台 \(countsLabel) 运行中"
        }
    }

    /// The agent's own turn is over or on hold: only this background work keeps it working.
    public var replacesWorking: Bool { phase != .alongside }

    /// For a row's working dots, what they stand for when only background work keeps the agent
    /// working (its summary, for VoiceOver); nil while the agent itself works. The row shows the
    /// working dots either way, as Fugue's tab rows do.
    public var rowNote: String? { replacesWorking ? summary : nil }

    /// What the log or the screen says about the agent's own turn, applied: a turn the log shows
    /// still going is not waiting, and one it shows over (or a screen saying "Waiting for …
    /// background agents") is, when subagents run.
    public func refined(ownTurnOver: Bool?) -> DeckBackgroundWork {
        guard let ownTurnOver, phase != .turnEnded else { return self }
        var out = self
        if phase == .waitingForAgents && !ownTurnOver {
            out.phase = .alongside
        } else if phase == .alongside && ownTurnOver && agentCount > 0 {
            out.phase = .waitingForAgents
        }
        return out
    }

    // MARK: Nesting

    /// The tasks as a tree, the way Claude Code lists them: a subagent's own subagents right
    /// after it (and after their earlier siblings), one level deeper, at any depth. Siblings keep
    /// the order they had (subagents first, oldest first). A task whose parent is not in the list
    /// (finished, or unknown) stays at the top level; so does every task when `parentOf` knows
    /// none, as for a log not on this Mac. Counts and phase are unchanged.
    ///
    /// `parentOf` gives the agent id that started a task (its meta's `parentAgentId`), nil for
    /// one started by the main conversation or not known.
    public func nested(parentOf: (DeckBackgroundTask) -> String?) -> DeckBackgroundWork {
        var firstIndex: [String: Int] = [:]
        for (i, task) in tasks.enumerated() where !task.id.isEmpty && firstIndex[task.id] == nil {
            firstIndex[task.id] = i
        }
        var parentIndex: [Int: Int] = [:]
        for (i, task) in tasks.enumerated() {
            if task.kind == .agent, let parent = parentOf(task), !parent.isEmpty, parent != task.id,
               let p = firstIndex[parent], p != i, tasks[p].kind == .agent {
                parentIndex[i] = p
            }
        }
        guard !parentIndex.isEmpty else {
            if tasks.allSatisfy({ $0.depth == 0 }) { return self }
            return DeckBackgroundWork(phase: phase, tasks: tasks.map { var t = $0; t.depth = 0; return t })
        }
        // Parents that lead back to the task (never seen; meta files gone wrong): it goes to the
        // top level, so every task stays listed.
        for i in tasks.indices where parentIndex[i] != nil {
            var current = parentIndex[i]
            var steps = 0
            while let c = current, steps <= tasks.count {
                if c == i { parentIndex[i] = nil; break }
                current = parentIndex[c]
                steps += 1
            }
        }
        var children: [Int: [Int]] = [:]
        for i in tasks.indices { if let p = parentIndex[i] { children[p, default: []].append(i) } }
        var out: [DeckBackgroundTask] = []
        out.reserveCapacity(tasks.count)
        func visit(_ i: Int, depth: Int) {
            var task = tasks[i]
            task.depth = depth
            out.append(task)
            for child in children[i] ?? [] { visit(child, depth: depth + 1) }
        }
        for i in tasks.indices where parentIndex[i] == nil { visit(i, depth: 0) }
        return DeckBackgroundWork(phase: phase, tasks: out)
    }

    // MARK: Ids

    /// Claude Code's task id prefixes (`local_agent` "a", `local_bash` "b", …).
    static func kind(ofTaskID id: String, app: String) -> DeckBackgroundTask.Kind {
        DeckBackgroundTask.Kind(BackgroundWorkClassifier.kind(ofTaskID: id, app: app))
    }

    /// An id that can name a file next to the session's log: letters and digits only.
    static func isSafeAgentID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    // MARK: The agent's own turn, from its log and its screen

    /// Whether the main conversation's turn is over by Claude Code's log (`~/.claude/projects/…/
    /// <session>.jsonl`): true after a reply that ended (`end_turn`) or a `turn_duration` record,
    /// false after a prompt, a tool call or its result, nil when the tail holds none of these.
    /// Subagents' records (`isSidechain`) and bookkeeping records are not the conversation.
    public static func claudeTurnOver(inLogLines lines: [String]) -> Bool? {
        var over: Bool?
        for line in lines {
            // Cheap filter first: most lines of a busy log are bookkeeping.
            guard line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\"")
                    || line.contains("turn_duration") else { continue }
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = obj["type"] as? String,
                  (obj["isSidechain"] as? Bool) != true else { continue }
            switch kind {
            case "assistant":
                let message = obj["message"] as? [String: Any]
                let stop = message?["stop_reason"] as? String
                over = stop == "end_turn" || stop == "stop_sequence"
            case "user":
                over = false
            case "system":
                if (obj["subtype"] as? String) == "turn_duration" { over = true }
            default:
                break
            }
        }
        return over
    }

    /// Claude Code's spinner line while it waits on background subagents:
    /// "✻ Waiting for 1 background agent to finish" (also "… and 2 dynamic workflows to finish").
    /// Only a spinner line near the bottom counts, not the phrase quoted in the conversation.
    public static func screenSaysWaitingForAgents(_ plain: String) -> Bool {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false).suffix(40)
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let first = line.unicodeScalars.first,
                  !CharacterSet.alphanumerics.contains(first),
                  !CharacterSet.whitespaces.contains(first) else { continue }
            let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("Waiting for ") else { continue }
            let tail = rest.dropFirst("Waiting for ".count)
            let digits = tail.prefix { $0.isNumber }
            guard !digits.isEmpty else { continue }
            let after = tail.dropFirst(digits.count)
            if after.hasPrefix(" background agent") { return true }
        }
        return false
    }

    /// The agent's own turn as its log and screen tell it, for `refined(ownTurnOver:)`: the
    /// screen's "Waiting for … background agents" first, then the log.
    public static func claudeOwnTurnOver(logLines: [String], screen: String) -> Bool? {
        if screenSaysWaitingForAgents(screen) { return true }
        return claudeTurnOver(inLogLines: logLines)
    }
}

extension DeckBlockSnapshot {
    /// What the agent has running apart from its own turn, nil when nothing does. Classified by
    /// `BackgroundWorkClassifier`, as Fugue classifies the same records for its tab rows.
    public var backgroundWork: DeckBackgroundWork? {
        guard let found = BackgroundWorkClassifier.classify(statuses.mapValues(\.backgroundRecord)) else { return nil }
        return DeckBackgroundWork(
            phase: DeckBackgroundWork.Phase(found.phase),
            tasks: found.tasks.map {
                DeckBackgroundTask(id: $0.id, title: $0.title, kind: DeckBackgroundTask.Kind($0.kind), updatedAtMs: $0.updatedAtMs)
            }
        )
    }
}

extension DeckProgramStatus {
    /// The fields the background classification reads.
    var backgroundRecord: BackgroundStatusRecord {
        BackgroundStatusRecord(id: id, state: state, app: app, message: message, title: title, updatedAtMs: updated_at_ms)
    }
}

extension DeckBackgroundWork.Phase {
    init(_ phase: BackgroundWorkPhase) {
        switch phase {
        case .alongside: self = .alongside
        case .waitingForAgents: self = .waitingForAgents
        case .turnEnded: self = .turnEnded
        }
    }
}

extension DeckBackgroundTask.Kind {
    init(_ kind: BackgroundTaskKind) {
        switch kind {
        case .agent: self = .agent
        case .shell: self = .shell
        case .other: self = .other
        }
    }
}

// MARK: - Subagents' own logs

/// A subagent whose conversation Deck shows read-only.
public struct DeckSubagentRef: Identifiable, Equatable, Sendable {
    /// Claude Code's agent id, empty when the log was reached from a tool call alone.
    public var agentID: String
    /// What it was asked to do, in a few words (the Agent call's description).
    public var title: String
    /// `<session>/subagents/agent-<id>.jsonl` on the host of `logs`.
    public var logPath: String
    public var logs: DeckSubagentLogs

    public var id: String { logPath }

    public init(agentID: String, title: String, logPath: String, logs: DeckSubagentLogs = .thisMac) {
        self.agentID = agentID
        self.title = title
        self.logPath = logPath
        self.logs = logs
    }

    /// The subagent's log for an agent id, beside the main session's log.
    public static func logPath(sessionLogPath: String, agentID: String) -> String? {
        guard DeckBackgroundWork.isSafeAgentID(agentID), sessionLogPath.hasSuffix(".jsonl") else { return nil }
        let url = URL(fileURLWithPath: sessionLogPath)
        // A subagent's own subagents log in the session's folder too.
        let sessionDir = url.deletingLastPathComponent().lastPathComponent == "subagents"
            ? url.deletingLastPathComponent().deletingLastPathComponent()
            : url.deletingPathExtension()
        return sessionDir.appendingPathComponent("subagents/agent-\(agentID).jsonl").path
    }

    /// The id in `agent-<id>.jsonl`.
    public static func agentID(fromLogPath path: String) -> String {
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return name.hasPrefix("agent-") ? String(name.dropFirst("agent-".count)) : ""
    }
}

/// `agent-<id>.meta.json`, which Claude Code writes beside a subagent's log.
public struct DeckSubagentMeta: Equatable, Sendable {
    public var agentType: String
    public var description: String
    public var model: String
    /// Set (true) once the subagent finished; absent while it runs.
    public var finished: Bool
    /// The subagent that started this one (`parentAgentId`); nil when the main conversation did.
    public var parentAgentID: String?
    /// 1 for a subagent the main conversation started, 2 for its own subagent, …; nil when the
    /// meta does not say (older Claude Code).
    public var spawnDepth: Int?

    public init(agentType: String = "", description: String = "", model: String = "", finished: Bool = false,
                parentAgentID: String? = nil, spawnDepth: Int? = nil) {
        self.agentType = agentType
        self.description = description
        self.model = model
        self.finished = finished
        self.parentAgentID = parentAgentID
        self.spawnDepth = spawnDepth
    }

    /// `agent-<id>.meta.json` beside `agent-<id>.jsonl`.
    public static func metaPath(logPath: String) -> String? {
        guard logPath.hasSuffix(".jsonl") else { return nil }
        return String(logPath.dropLast(".jsonl".count)) + ".meta.json"
    }

    public static func load(logPath: String) -> DeckSubagentMeta? {
        guard let metaPath = metaPath(logPath: logPath),
              let data = FileManager.default.contents(atPath: metaPath) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> DeckSubagentMeta? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let parent = (obj["parentAgentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeckSubagentMeta(
            agentType: (obj["agentType"] as? String) ?? "",
            description: (obj["description"] as? String) ?? "",
            model: (obj["model"] as? String) ?? (obj["resolvedModel"] as? String) ?? "",
            finished: (obj["finished"] as? Bool) ?? false,
            parentAgentID: (parent?.isEmpty ?? true) ? nil : parent,
            spawnDepth: (obj["spawnDepth"] as? NSNumber)?.intValue
        )
    }
}

/// Which subagent started which, read from the subagents' meta files (`parentAgentId`), for
/// nesting the background strip. Claude Code's program status records and fugue-server's
/// activity carry no parent, and a subagent's log names its parent only in passing (a
/// SendMessage); the meta is written when the subagent starts and its parent never changes.
///
/// So a meta is read once per subagent and its answer kept; one not found (not written yet, or
/// a log on another Mac) is tried again no sooner than `retryAfter`. Asked on the main thread
/// while views are built: a few tiny files, read once each.
public final class DeckSubagentParents {
    /// The parent id per meta path; "" for a subagent the main conversation started.
    private var known: [String: String] = [:]
    /// When a meta path was last looked for and not found.
    private var missed: [String: Date] = [:]
    public let retryAfter: TimeInterval
    /// Kept at most; past it the cache starts over (a long session's finished subagents).
    public let limit: Int
    /// Meta files read so far (for tests).
    public private(set) var reads = 0

    public init(retryAfter: TimeInterval = 3, limit: Int = 512) {
        self.retryAfter = retryAfter
        self.limit = limit
    }

    /// The id of the subagent that started `agentID` in the session whose main log is
    /// `sessionLogPath`; nil when the main conversation did or when it is not known.
    public func parent(ofAgent agentID: String, sessionLogPath: String, now: Date = Date()) -> String? {
        guard let log = DeckSubagentRef.logPath(sessionLogPath: sessionLogPath, agentID: agentID),
              let path = DeckSubagentMeta.metaPath(logPath: log) else { return nil }
        if let parent = known[path] { return parent.isEmpty ? nil : parent }
        if let at = missed[path], now.timeIntervalSince(at) < retryAfter { return nil }
        reads += 1
        guard let data = FileManager.default.contents(atPath: path), let meta = DeckSubagentMeta.parse(data) else {
            if missed.count >= limit { missed.removeAll() }
            missed[path] = now
            return nil
        }
        if known.count >= limit { known.removeAll() }
        known[path] = meta.parentAgentID ?? ""
        missed[path] = nil
        return meta.parentAgentID
    }
}
