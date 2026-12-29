import Foundation

/// Active, paused, or completed `/goal` state for a long-running agent conversation
/// (Cursor CLI's `CreateGoal` / `UpdateGoal` tools, Claude Code's `goal_status` log records
/// (`DeckClaudeGoal`), and the live `Goal active` / `Goal paused` banner).
public struct DeckGoalState: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case active
        case paused
        case complete
    }

    public var objective: String
    public var status: Status
    /// Live duration string reported by Cursor CLI's banner (e.g. `"12m 30s"`), nil when absent.
    public var duration_label: String?

    public init(objective: String, status: Status, duration_label: String? = nil) {
        self.objective = objective
        self.status = status
        self.duration_label = duration_label
    }
}

public enum DeckGoalParser {
    /// Cursor's `Goal active (12m 30s)` / `Goal paused` / `Goal complete`, Claude Code's
    /// `Goal achieved`, Codex's and TRAE's `Pursuing goal (…)`, `Goal paused (/goal resume)`,
    /// `Goal stalled (/goal resume)`, `Goal hit usage limits (/goal resume)` and `Goal achieved (…)`.
    private static let screenGoalRegex = try! NSRegularExpression(
        pattern: #"(?:Goal\s+(active|paused|stalled|achieved|complete(?:d)?|hit\s+usage\s+limits)|(Pursuing)\s+goal)(?:\s*\(([^)]+)\))?"#,
        options: [.caseInsensitive]
    )

    /// Extracts the current `/goal` state from Cursor's `store.db` messages (`CreateGoal`,
    /// `UpdateGoal`) and refines it with the live terminal screen (`Goal active (12m 30s)` /
    /// `Goal paused (4m 10s)`). A `/goal <text>` prompt alone is no goal: Cursor sends it to the
    /// model as a message, and a goal exists only once the model calls `CreateGoal` (user report
    /// 2026-12-09: `/goal clear` showed a goal "clear" in progress, though none had been created).
    /// Cursor draws its banner under the prompt whenever a goal is active or paused, so a screen
    /// read without it ends one: a goal cleared, or the agent gone.
    public static func extract(inCursorMessages messages: [[String: Any]], screen: String) -> DeckGoalState? {
        merged(goal(inCursorMessages: messages), screen: screen)
    }

    /// The goal as the chat's messages leave it, before the screen's banner is taken into account.
    static func goal(inCursorMessages messages: [[String: Any]]) -> DeckGoalState? {
        var state = CursorGoalFold()
        for message in messages { fold(message, into: &state) }
        return state.goal
    }

    /// What the goal scan carries from one message to the next.
    struct CursorGoalFold {
        var goal: DeckGoalState?
        /// The objective of the last `/goal <objective>` prompt, for a `CreateGoal` that names none.
        var requestedObjective = ""
        /// The goal came from an `UpdateGoal` with no goal tool call before it among the messages:
        /// Cursor summarised a long chat and its root no longer lists the older messages, though
        /// the store still holds them (`UpdateGoal` names only a status). Its objective is the
        /// last `/goal <objective>` prompt's, if any, until the store's `CreateGoal` is found
        /// (`DeckLocalTrackAReader.cursorStoreRead`).
        var objectiveLost = false
        /// A `CreateGoal` or `UpdateGoal` was folded: the goal's history starts among the messages.
        var sawGoalTool = false
    }

    /// `/goal clear`, `/goal pause`, …: a `/goal` prompt naming no objective.
    private static let goalSubcommands: Set<String> = ["clear", "pause", "resume", "status", "stop", "cancel"]

    /// One message folded into the goal scan (`CursorChatMemory` folds only the messages added
    /// since its last read).
    static func fold(_ message: [String: Any], into state: inout CursorGoalFold) {
        let role = message["role"] as? String ?? ""
        let parts: [[String: Any]] = {
            if let list = message["content"] as? [[String: Any]] { return list }
            if let text = message["content"] as? String { return [["type": "text", "text": text]] }
            return []
        }()

        if role == "user" {
            let raw = parts.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }.joined(separator: "\n")
            if let query = DeckLocalTrackAReader.cursorUserQuery(raw),
               let obj = parseSlashGoalObjective(query) {
                state.requestedObjective = goalSubcommands.contains(obj.lowercased()) ? "" : obj
            }
        } else if role == "assistant" {
            for part in parts where (part["type"] as? String) == "tool-call" {
                guard let (toolName, toolArgs) = unwrapGoalTool(part) else { continue }
                if toolName == "CreateGoal" {
                    let objective = (toolArgs["objective"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    state.goal = DeckGoalState(objective: objective.isEmpty ? state.requestedObjective : objective, status: .active)
                    state.objectiveLost = false
                } else if toolName == "UpdateGoal" {
                    let rawStatus = (toolArgs["status"] as? String)?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let nextStatus: DeckGoalState.Status? = {
                        switch rawStatus {
                        case "complete", "completed": return .complete
                        case "paused": return .paused
                        case "active": return .active
                        default: return nil
                        }
                    }()
                    if rawStatus == "cleared" || rawStatus == "canceled" || rawStatus == "cancelled" {
                        state.goal = nil
                        state.objectiveLost = false
                    } else if let nextStatus {
                        if var current = state.goal {
                            current.status = nextStatus
                            state.goal = current
                        } else {
                            state.goal = DeckGoalState(objective: state.requestedObjective, status: nextStatus)
                            state.objectiveLost = !state.sawGoalTool
                        }
                    }
                }
                state.sawGoalTool = true
            }
        }
    }

    /// The messages' goal with the screen's live banner applied. An active or paused banner with
    /// no goal logged shows `unknownObjective` as the goal's text; a completed one alone shows
    /// nothing (an achieved goal whose text is unknown, or a line left over from one cleared since).
    static func merged(_ logged: DeckGoalState?, screen: String, unknownObjective: String = "长期目标执行中") -> DeckGoalState? {
        var goal = logged
        if let screenStatus = parseScreenBanner(screen) {
            if var current = goal {
                // Screen banner is live authoritative for active vs paused and carries duration.
                if current.status != .complete || screenStatus.status == .active {
                    current.status = screenStatus.status
                }
                current.duration_label = screenStatus.duration
                goal = current
            } else if screenStatus.status != .complete {
                goal = DeckGoalState(
                    objective: unknownObjective,
                    status: screenStatus.status,
                    duration_label: screenStatus.duration
                )
            }
        } else if !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, goal?.status != .complete {
            goal = nil
        }

        return goal
    }

    /// Extracts `/goal` banner directly from a terminal screen when no `store.db` is available.
    public static func parseScreenBanner(_ screen: String) -> (status: DeckGoalState.Status, duration: String?)? {
        guard !screen.isEmpty else { return nil }
        let plain = DeckTranscriptFallback.stripANSI(screen)
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false).suffix(30)
        for line in lines.reversed() {
            let trimmed = String(line).trimmingCharacters(in: .whitespaces)
            guard trimmed.range(of: "goal", options: .caseInsensitive) != nil else { continue }
            let ns = trimmed as NSString
            guard let m = screenGoalRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 2 else { continue }
            func group(_ index: Int) -> String? {
                m.numberOfRanges > index && m.range(at: index).location != NSNotFound ? ns.substring(with: m.range(at: index)) : nil
            }
            let word = (group(1) ?? group(2) ?? "").lowercased()
            // Codex's `(/goal resume)` is a hint, not a duration.
            let duration = group(3)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let status: DeckGoalState.Status
            if word == "paused" || word == "stalled" || word.hasPrefix("hit") {
                status = .paused
            } else if word.hasPrefix("complete") || word == "achieved" {
                status = .complete
            } else {
                status = .active
            }
            return (status, duration?.isEmpty == false && duration?.hasPrefix("/") == false ? duration : nil)
        }
        return nil
    }

    static func parseSlashGoalObjective(_ prompt: String) -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("/goal") else { return nil }
        let after = trimmed.dropFirst(5)
        guard let first = after.first, first.isWhitespace else { return nil }
        let objective = after.trimmingCharacters(in: .whitespacesAndNewlines)
        return objective.isEmpty ? nil : objective
    }

    static func unwrapGoalTool(_ part: [String: Any]) -> (name: String, args: [String: Any])? {
        let rawName = part["toolName"] as? String ?? ""
        let rawArgs = part["args"] as? [String: Any] ?? [:]
        if rawName == "CreateGoal" || rawName == "UpdateGoal" {
            return (rawName, rawArgs)
        }
        if rawName == "CallDynamicTool",
           let innerName = rawArgs["toolName"] as? String,
           (innerName == "CreateGoal" || innerName == "UpdateGoal") {
            let innerArgs = (rawArgs["arguments"] as? [String: Any]) ?? [:]
            return (innerName, innerArgs)
        }
        return nil
    }
}
