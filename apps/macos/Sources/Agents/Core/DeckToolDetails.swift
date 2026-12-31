import Foundation

/// A file an agent's edit tool changed, as the hunks of a unified diff, so the conversation can
/// show the edit the way `git diff` does.
public struct DeckToolFileChange: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case added, modified, deleted
    }

    public struct Hunk: Codable, Equatable, Sendable {
        /// nil when the log gave the edit without its place in the file (an edit still running).
        public var oldStart: Int?
        public var newStart: Int?
        /// Diff lines, each starting with " ", "-" or "+".
        public var lines: [String]

        public init(oldStart: Int?, newStart: Int?, lines: [String]) {
            self.oldStart = oldStart
            self.newStart = newStart
            self.lines = lines
        }
    }

    public var path: String
    public var status: Status
    public var hunks: [Hunk]
    public var additions: Int
    public var deletions: Int
    /// Lines left out so a huge change (a generated file) does not swamp the conversation.
    public var omittedLines: Int

    public var id: String { path }

    public var fileName: String { (path as NSString).lastPathComponent }

    public var directory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }

    /// Lines kept per file. A diff longer than this is cut, with the rest counted.
    public static let maxLines = 400

    public init(path: String, status: Status, hunks: [Hunk]) {
        self.path = path
        self.status = status
        var additions = 0
        var deletions = 0
        var kept: [Hunk] = []
        var budget = Self.maxLines
        var omitted = 0
        for hunk in hunks {
            for line in hunk.lines {
                if line.hasPrefix("+") { additions += 1 } else if line.hasPrefix("-") { deletions += 1 }
            }
            guard budget > 0 else {
                omitted += hunk.lines.count
                continue
            }
            var cut = hunk
            if hunk.lines.count > budget {
                omitted += hunk.lines.count - budget
                cut.lines = Array(hunk.lines.prefix(budget))
            }
            budget -= cut.lines.count
            if !cut.lines.isEmpty { kept.append(cut) }
        }
        self.hunks = kept
        self.additions = additions
        self.deletions = deletions
        self.omittedLines = omitted
    }

    // MARK: - Building one

    /// A new file: every line added.
    public static func added(path: String, content: String) -> DeckToolFileChange {
        let lines = splitLines(content).map { "+" + $0 }
        return DeckToolFileChange(path: path, status: .added, hunks: lines.isEmpty ? [] : [Hunk(oldStart: 0, newStart: 1, lines: lines)])
    }

    public static func deleted(path: String, content: String) -> DeckToolFileChange {
        let lines = splitLines(content).map { "-" + $0 }
        return DeckToolFileChange(path: path, status: .deleted, hunks: lines.isEmpty ? [] : [Hunk(oldStart: 1, newStart: 0, lines: lines)])
    }

    /// `old` replaced by `new` somewhere in the file: the line diff between the two, without
    /// line numbers. An agent's edit carries a few unchanged lines around the change, which come
    /// out as context.
    public static func replacementHunk(old: String, new: String) -> Hunk {
        Hunk(oldStart: nil, newStart: nil, lines: lineDiff(splitLines(old), splitLines(new)))
    }

    /// A unified diff of one file, with or without `---`/`+++` headers.
    public static func unifiedDiff(path: String, text: String, status: Status = .modified) -> DeckToolFileChange {
        var hunks: [Hunk] = []
        var current: Hunk?
        for raw in splitLines(text) {
            if raw.hasPrefix("@@") {
                if let current { hunks.append(current) }
                let (old, new) = hunkStarts(raw)
                current = Hunk(oldStart: old, newStart: new, lines: [])
                continue
            }
            if current == nil {
                // File headers come before the first hunk; a diff without any hunk header is
                // taken as one hunk without line numbers.
                if raw.hasPrefix("diff --git") || raw.hasPrefix("--- ") || raw.hasPrefix("+++ ")
                    || raw.hasPrefix("index ") || raw.hasPrefix("new file mode") || raw.hasPrefix("deleted file mode") {
                    continue
                }
                current = Hunk(oldStart: nil, newStart: nil, lines: [])
            }
            if raw.hasPrefix("\\") { continue } // "\ No newline at end of file"
            if raw.isEmpty {
                current?.lines.append(" ")
            } else if let first = raw.first, first == "+" || first == "-" || first == " " {
                current?.lines.append(raw)
            } else {
                current?.lines.append(" " + raw)
            }
        }
        if let current, !current.lines.isEmpty { hunks.append(current) }
        return DeckToolFileChange(path: path, status: status, hunks: hunks)
    }

    /// The `structuredPatch` Claude Code logs with the result of an Edit, MultiEdit or Write.
    public static func claudeStructuredPatch(path: String, patch: [[String: Any]], status: Status) -> DeckToolFileChange {
        let hunks = patch.map { hunk -> Hunk in
            Hunk(
                oldStart: hunk["oldStart"] as? Int,
                newStart: hunk["newStart"] as? Int,
                lines: ((hunk["lines"] as? [String]) ?? []).filter { !$0.hasPrefix("\\") }.map { $0.isEmpty ? " " : $0 }
            )
        }
        return DeckToolFileChange(path: path, status: status, hunks: hunks)
    }

    /// Codex's file changes. Its own log keeps a map from path to
    /// `{type: add|delete|update, content | unified_diff}`; the app-server sends a list of
    /// `{path, kind: {type}, diff}`, where `diff` holds the content of an added or deleted file.
    public static func codexChanges(_ raw: Any?) -> [DeckToolFileChange] {
        func change(path: String, type: String, body: String?) -> DeckToolFileChange {
            switch type {
            case "add": return added(path: path, content: body ?? "")
            case "delete": return deleted(path: path, content: body ?? "")
            default: return unifiedDiff(path: path, text: body ?? "")
            }
        }
        if let map = raw as? [String: Any] {
            return map.keys.sorted().compactMap { path in
                guard let entry = map[path] as? [String: Any] else { return nil }
                let type = (entry["type"] as? String) ?? "update"
                let body = (entry["unified_diff"] as? String) ?? (entry["content"] as? String) ?? (entry["diff"] as? String)
                let target = (entry["move_path"] as? String) ?? path
                return change(path: target, type: type, body: body)
            }
        }
        if let list = raw as? [[String: Any]] {
            return list.compactMap { entry in
                guard let path = entry["path"] as? String else { return nil }
                let kind = entry["kind"]
                let type = ((kind as? [String: Any])?["type"] as? String) ?? (kind as? String) ?? "update"
                let target = ((kind as? [String: Any])?["move_path"] as? String) ?? path
                return change(path: target, type: type, body: (entry["diff"] as? String) ?? (entry["unified_diff"] as? String) ?? (entry["content"] as? String))
            }
        }
        return []
    }

    // MARK: - Helpers

    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }

    private static func hunkStarts(_ header: String) -> (Int?, Int?) {
        // "@@ -13,3 +13,4 @@ context"
        let parts = header.split(separator: " ")
        func start(_ prefix: Character) -> Int? {
            guard let part = parts.first(where: { $0.first == prefix }) else { return nil }
            return Int(part.dropFirst().split(separator: ",").first ?? "")
        }
        return (start("-"), start("+"))
    }

    /// The lines of `a` and `b` as a diff: common lines as context, the rest removed and added.
    /// A longest-common-subsequence table, after trimming the shared head and tail; very large
    /// inputs fall back to "all removed, all added".
    static func lineDiff(_ a: [String], _ b: [String]) -> [String] {
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let midA = Array(a[head..<(a.count - tail)])
        let midB = Array(b[head..<(b.count - tail)])

        var middle: [String] = []
        if midA.count * midB.count > 250_000 || midA.isEmpty || midB.isEmpty {
            middle = midA.map { "-" + $0 } + midB.map { "+" + $0 }
        } else {
            let n = midA.count, m = midB.count
            var table = [Int32](repeating: 0, count: (n + 1) * (m + 1))
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * (m + 1) + j] = midA[i] == midB[j]
                        ? table[(i + 1) * (m + 1) + j + 1] + 1
                        : max(table[(i + 1) * (m + 1) + j], table[i * (m + 1) + j + 1])
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, midA[i] == midB[j] {
                    middle.append(" " + midA[i]); i += 1; j += 1
                } else if j < m, i == n || table[i * (m + 1) + j + 1] >= table[(i + 1) * (m + 1) + j] {
                    middle.append("+" + midB[j]); j += 1
                } else {
                    middle.append("-" + midA[i]); i += 1
                }
            }
            // Removals before additions within each changed stretch, as git prints them.
            var ordered: [String] = []
            var removed: [String] = []
            var addedLines: [String] = []
            func flush() { ordered += removed + addedLines; removed = []; addedLines = [] }
            for line in middle {
                if line.hasPrefix("-") { removed.append(line) } else if line.hasPrefix("+") { addedLines.append(line) } else { flush(); ordered.append(line) }
            }
            flush()
            middle = ordered
        }
        return a[0..<head].map { " " + $0 } + middle + a[(a.count - tail)...].map { " " + $0 }
    }
}

/// An item of an agent's to-do list (Claude Code's TodoWrite).
public struct DeckToolTodo: Codable, Equatable, Sendable {
    public var text: String
    /// "pending", "in_progress" or "completed".
    public var status: String

    public init(text: String, status: String) {
        self.text = text
        self.status = status
    }
}

/// What Claude Code's tools mean, from the input it logs with a call and the result it logs after.
enum DeckClaudeTools {
    static func summary(name: String, input: [String: Any]?, cwd: String?) -> DeckToolSummary {
        let input = input ?? [:]
        func string(_ key: String) -> String? {
            let value = (input[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (value?.isEmpty ?? true) ? nil : value
        }
        func relative(_ path: String?) -> String {
            guard let path else { return "" }
            if let cwd, !cwd.isEmpty, path.hasPrefix(cwd.hasSuffix("/") ? cwd : cwd + "/") {
                return String(path.dropFirst(cwd.hasSuffix("/") ? cwd.count : cwd.count + 1))
            }
            return path
        }

        var tool = DeckToolSummary(name: name)
        switch name {
        case "Bash":
            tool.detail = string("command") ?? ""
            tool.hint = string("description")
        case "Read":
            tool.detail = relative(string("file_path"))
            if let offset = input["offset"] as? Int, let limit = input["limit"] as? Int {
                tool.resultSummary = "L\(offset)–\(offset + limit - 1)"
            }
        case "Edit":
            let path = relative(string("file_path"))
            tool.detail = path
            let hunk = DeckToolFileChange.replacementHunk(old: (input["old_string"] as? String) ?? "", new: (input["new_string"] as? String) ?? "")
            tool.fileChanges = [DeckToolFileChange(path: path, status: .modified, hunks: [hunk])]
            if (input["replace_all"] as? Bool) == true { tool.resultSummary = "全部替换" }
        case "MultiEdit":
            let path = relative(string("file_path"))
            tool.detail = path
            let hunks = ((input["edits"] as? [[String: Any]]) ?? []).map {
                DeckToolFileChange.replacementHunk(old: ($0["old_string"] as? String) ?? "", new: ($0["new_string"] as? String) ?? "")
            }
            tool.fileChanges = [DeckToolFileChange(path: path, status: .modified, hunks: hunks)]
        case "Write":
            let path = relative(string("file_path"))
            tool.detail = path
            tool.fileChanges = [DeckToolFileChange.added(path: path, content: (input["content"] as? String) ?? "")]
        case "NotebookEdit":
            tool.detail = relative(string("notebook_path"))
        case "Grep":
            tool.detail = [string("pattern"), string("glob"), string("path").map(relative)].compactMap { $0 }.joined(separator: " · ")
        case "Glob":
            tool.detail = [string("pattern"), string("path").map(relative)].compactMap { $0 }.joined(separator: " · ")
        case "WebFetch":
            tool.detail = string("url") ?? ""
            tool.hint = string("prompt")
        case "WebSearch":
            tool.detail = string("query") ?? ""
        case "Task", "Agent":
            tool.detail = string("description") ?? ""
            tool.hint = string("prompt").map { String($0.prefix(600)) }
            tool.resultSummary = string("subagent_type")
        case "REPL":
            // The code is what ran; its description, when given, says why.
            tool.detail = string("code") ?? string("description") ?? ""
            tool.hint = string("description")
        case "Poll":
            tool.detail = "等待后台事件"
        case "Skill":
            tool.detail = [string("skill"), string("args")].compactMap { $0 }.joined(separator: " ")
        case "SendMessage":
            tool.detail = string("to").map { "→ \($0)" } ?? ""
            tool.hint = string("summary") ?? string("message").map { String($0.prefix(600)) }
        case "TaskStop", "KillShell":
            tool.detail = string("task_id") ?? string("shell_id") ?? ""
        case "ScheduleWakeup":
            let delay = (input["delaySeconds"] as? Int).map { "\($0)s 后" }
            tool.detail = [delay, string("reason")].compactMap { $0 }.joined(separator: " · ")
            tool.hint = string("prompt")
        case "AskUserQuestion":
            let questions = (input["questions"] as? [[String: Any]]) ?? []
            tool.detail = (questions.first?["question"] as? String) ?? ""
            tool.output = questions.map { q in
                let options = ((q["options"] as? [[String: Any]]) ?? []).compactMap { $0["label"] as? String }
                return ([(q["question"] as? String) ?? ""] + options.map { "  · \($0)" }).joined(separator: "\n")
            }.joined(separator: "\n\n")
        case "ExitPlanMode":
            tool.detail = "计划"
            tool.output = string("plan")
        case "TodoWrite":
            let todos = ((input["todos"] as? [[String: Any]]) ?? []).map {
                DeckToolTodo(text: ($0["content"] as? String) ?? "", status: ($0["status"] as? String) ?? "pending")
            }
            tool.todos = todos
            let done = todos.filter { $0.status == "completed" }.count
            tool.detail = todos.first(where: { $0.status == "in_progress" })?.text ?? ""
            tool.resultSummary = "\(done)/\(todos.count)"
        default:
            let keys = ["command", "file_path", "path", "pattern", "query", "url", "description", "intention",
                        "prompt", "code", "skill", "task_id", "to", "message", "title", "name", "summary"]
            tool.detail = keys.lazy.compactMap { string($0) }.first.map { String($0.prefix(140)) } ?? ""
        }
        if !(tool.fileChanges ?? []).isEmpty {
            tool.filePaths = tool.fileChanges?.map(\.path)
        }
        return tool
    }

    /// What the result adds: the edit with its line numbers, how much was read or found.
    static func applyResult(_ result: [String: Any], to tool: inout DeckToolSummary) {
        // A subagent or command sent to the background: its launch text is bookkeeping (and
        // tells the model not to quote it); its result comes later, in a task notification.
        if (result["status"] as? String) == "async_launched" || (result["isAsync"] as? Bool) == true {
            tool.output = nil
            tool.resultSummary = [tool.resultSummary, "后台运行中"].compactMap { $0 }.joined(separator: " · ")
        } else if result["backgroundTaskId"] is String {
            tool.output = nil
            tool.resultSummary = "后台运行中"
        }
        // A subagent that ran in the foreground: its report and what it took.
        if (result["status"] as? String) == "completed", let content = result["content"] as? [[String: Any]] {
            let report = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !report.isEmpty { tool.output = String(report.prefix(8000)) }
            tool.resultSummary = DeckClaudeTaskNotification.stats(
                agentType: result["agentType"] as? String,
                toolUses: result["totalToolUseCount"] as? Int,
                tokens: result["totalTokens"] as? Int
            )
            if let ms = result["totalDurationMs"] as? Int, ms > 0 { tool.durationMs = ms }
        }
        if let answers = result["answers"] as? [String: Any], !answers.isEmpty {
            tool.resultSummary = answers.values.compactMap { $0 as? String }.joined(separator: "、")
        }
        if let bashDiff = (result["bashEditDiff"] as? [String: Any])?["files"] as? [[String: Any]] {
            let changes = bashDiff.compactMap { file -> DeckToolFileChange? in
                guard let path = file["filePath"] as? String, let hunks = file["hunks"] as? [[String: Any]] else { return nil }
                return DeckToolFileChange.claudeStructuredPatch(path: path, patch: hunks, status: .modified)
            }
            if !changes.isEmpty { tool.fileChanges = changes }
        }
        if let patch = result["structuredPatch"] as? [[String: Any]], !patch.isEmpty,
           let path = tool.fileChanges?.first?.path ?? (result["filePath"] as? String) {
            let created = (result["type"] as? String) == "create"
            tool.fileChanges = [DeckToolFileChange.claudeStructuredPatch(path: path, patch: patch, status: created ? .added : .modified)]
        }
        if let file = result["file"] as? [String: Any],
           let start = file["startLine"] as? Int, let count = file["numLines"] as? Int, count > 0 {
            let total = file["totalLines"] as? Int
            tool.resultSummary = (start <= 1 && total == count) ? "\(count) 行" : "L\(start)–\(start + count - 1)"
        }
        if tool.name == "Grep" || tool.name == "Glob" {
            if (result["mode"] as? String) == "content", let lines = result["numLines"] as? Int {
                tool.resultSummary = "\(lines) 行"
            } else if let files = result["numFiles"] as? Int {
                tool.resultSummary = "\(files) 个文件"
            }
        }
        if let ms = result["durationMs"] as? Int, ms > 0, tool.durationMs == nil {
            tool.durationMs = ms
        }
    }
}

/// Claude Code's report that a background command, monitor or subagent finished, logged as a
/// user message (or handed over mid-turn): `<task-notification><tool-use-id>…</tool-use-id>
/// <status>completed</status><summary>…</summary><result>…</result><usage>…</usage>`.
struct DeckClaudeTaskNotification {
    let toolUseID: String?
    let status: String
    let summary: String
    let result: String?
    let toolUses: Int?
    let tokens: Int?
    let durationMs: Int?

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<task-notification>") else { return nil }
        func tag(_ name: String) -> String? {
            guard let open = trimmed.range(of: "<\(name)>"),
                  let close = trimmed.range(of: "</\(name)>", range: open.upperBound..<trimmed.endIndex) else { return nil }
            let value = trimmed[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        toolUseID = tag("tool-use-id")
        status = tag("status") ?? ""
        summary = tag("summary") ?? ""
        result = tag("result")
        toolUses = tag("tool_uses").flatMap { Int($0) }
        tokens = tag("subagent_tokens").flatMap { Int($0) }
        durationMs = tag("duration_ms").flatMap { Int($0) }
    }

    /// "Background command "…" completed (exit code 2)".
    var exitCode: Int? {
        guard let range = summary.range(of: "(exit code ", options: .backwards) else { return nil }
        return Int(summary[range.upperBound...].prefix { $0.isNumber || $0 == "-" })
    }

    /// Fills in the call that started the work, wherever it is in the conversation. A monitor's
    /// running events, and work whose call has left the window, change nothing.
    func apply(to turns: inout [DeckTranscriptTurn]) {
        guard let toolUseID, ["completed", "failed", "killed", "stopped"].contains(status) else { return }
        for t in turns.indices.reversed() where turns[t].kind == .assistant {
            guard let s = turns[t].steps.firstIndex(where: { $0.kind == .tool && $0.itemID == toolUseID }),
                  var tool = turns[t].steps[s].tool else { continue }
            if let result { tool.output = String(result.prefix(8000)) }
            if let durationMs, durationMs > 0 { tool.durationMs = durationMs }
            if let exitCode { tool.exitCode = exitCode }
            switch status {
            case "completed":
                tool.resultSummary = Self.stats(agentType: nil, toolUses: toolUses, tokens: tokens)
                    ?? (tool.resultSummary?.replacingOccurrences(of: " · 后台运行中", with: "").replacingOccurrences(of: "后台运行中", with: ""))
                if exitCode.map({ $0 != 0 }) == true { tool.isError = true }
            case "failed":
                tool.isError = true
                tool.resultSummary = "失败"
            default:
                tool.resultSummary = "已停止"
            }
            if tool.resultSummary?.isEmpty == true { tool.resultSummary = nil }
            turns[t].steps[s].tool = tool
            return
        }
    }

    static func stats(agentType: String?, toolUses: Int?, tokens: Int?) -> String? {
        let parts = [agentType, toolUses.map { "\($0) 次工具" }, tokens.map { "\(Self.tokens($0)) tok" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func tokens(_ n: Int) -> String {
        n >= 1000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }
}
