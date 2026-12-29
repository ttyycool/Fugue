import CTerminal
import Darwin
import Foundation
import FugueFoundation
import os
import SQLite3

/// Track A for coding agents running interactively in a Fugue pane (agy, Claude Code, Codex/TRAE,
/// Cursor).
///
/// Every supported agent writes an append-only structured log of the conversation in which the
/// reply text, thinking and tool calls are separate fields. Rendering that log into the agents' own
/// terminal layout (`> prompt`, two-space-indented reply text, `● Tool(detail)` rows) gives the
/// Feishu stream buffer a stable, append-only "screen": live spinner rows, hard wraps, redraws and
/// composer drafts never leak into cards, while `agy` steps that only contain `thinking` (with no
/// formal `content` reply) surface a single bounded concluding summary line (`  💭 ...`) matching
/// `agy`'s collapsed `▸ Thought for ...` preview.
/// File-system stamp identifying the exact transcript revision read by Track A.
/// Used by Feishu sync revision checks to detect late JSONL / SQLite flushes on
/// quiet background tabs even when the terminal PTY emits no new bytes.
public struct AgentTranscriptFileStamp: Equatable, Sendable {
    public let inode: UInt64
    public let size: UInt64
    public let mtimeSec: Int
    public let mtimeNsec: Int
    public let walSize: Int64
    public let walMtimeSec: Int
    public let walMtimeNsec: Int

    public init(
        inode: UInt64,
        size: UInt64,
        mtimeSec: Int,
        mtimeNsec: Int,
        walSize: Int64 = 0,
        walMtimeSec: Int = 0,
        walMtimeNsec: Int = 0
    ) {
        self.inode = inode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.walSize = walSize
        self.walMtimeSec = walMtimeSec
        self.walMtimeNsec = walMtimeNsec
    }

    public init(sqliteStamp: SQLiteQueryOnlyReader.FileStamp) {
        // `SQLiteQueryOnlyReader` opens active WAL databases read-only, but when it falls back to
        // `READWRITE` + `SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE` for a clean WAL DB without sidecars,
        // SQLite can still materialize a 0-byte `-wal` file with a fresh mtime. Normalize absent
        // and 0-byte WAL files identically so empty WAL creation never causes a spurious revision
        // mismatch.
        let hasWalBytes = sqliteStamp.walSize > 0
        self.init(
            inode: 0,
            size: UInt64(max(0, sqliteStamp.dbSize)),
            mtimeSec: sqliteStamp.dbSec,
            mtimeNsec: sqliteStamp.dbNsec,
            walSize: hasWalBytes ? sqliteStamp.walSize : 0,
            walMtimeSec: hasWalBytes ? sqliteStamp.walSec : 0,
            walMtimeNsec: hasWalBytes ? sqliteStamp.walNsec : 0
        )
    }
}

/// One read of an agent's record: the virtual screen Feishu streams, the latest turn's summary, and
/// when the record last changed.
public struct AgentTranscriptReading: Sendable {
    public static let defaultMaxTurns = 4
    public let lines: [String]
    public let summary: AgentTrackATranscript?
    public let modifiedAt: Date
    /// Inode of the underlying JSONL transcript file when backed by `AgentTranscriptTailReader`.
    public let fileInode: UInt64?
    /// Committed byte offset read from the JSONL file at the time of this snapshot.
    public let committedOffset: UInt64?
    /// Exact on-disk stat stamp observed when this reading was produced (JSONL or SQLite + WAL).
    public let fileStamp: AgentTranscriptFileStamp?
    /// Exact starting byte offsets of the user turns rendered into `lines` (oldest to newest,
    /// capped to `maxTurns`), enabling exact pre-clear vs post-clear turn boundary detection even
    /// when adjacent turns share identical prompt/reply text.
    public let renderedTurnStartOffsets: [UInt64]
    /// Exact line indices inside `lines` where each rendered user turn starts (aligned 1:1 with
    /// `renderedTurnStartOffsets`, immune to unclosed Markdown code fences in earlier turns).
    public let renderedTurnStartLineIndices: [Int]

    public init(
        lines: [String],
        summary: AgentTrackATranscript?,
        modifiedAt: Date,
        fileInode: UInt64? = nil,
        committedOffset: UInt64? = nil,
        fileStamp: AgentTranscriptFileStamp? = nil,
        renderedTurnStartOffsets: [UInt64] = [],
        renderedTurnStartLineIndices: [Int] = []
    ) {
        self.lines = lines
        self.summary = summary
        self.modifiedAt = modifiedAt
        self.fileInode = fileInode
        self.committedOffset = committedOffset
        self.fileStamp = fileStamp
        self.renderedTurnStartOffsets = renderedTurnStartOffsets
        self.renderedTurnStartLineIndices = renderedTurnStartLineIndices
    }
}

/// Builds the agent-style virtual screen shared by all renderers.
public struct AgentVirtualScreenBuilder: Sendable {
    public private(set) var lines: [String] = []
    public private(set) var promptLineIndices: [Int] = []
    public private(set) var promptByteOffsets: [UInt64] = []
    private var lastWasTool = false

    public init() {}

    public mutating func appendPrompt(_ text: String, byteOffset: UInt64? = nil) {
        let promptLines = AgentTranscriptExtractor.splitLinesFast(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let first = promptLines.first, !first.isEmpty || promptLines.count > 1 else { return }
        var block = ["> \(first)"]
        block.append(contentsOf: promptLines.dropFirst().map { $0.isEmpty ? "" : "  \($0)" })
        append(block, isTool: false)
        promptLineIndices.append(lines.count - block.count)
        if let byteOffset {
            promptByteOffsets.append(byteOffset)
        }
    }

    public mutating func appendReply(_ text: String) {
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return }
        append(AgentTranscriptExtractor.splitLinesFast(reply).map { $0.isEmpty ? "" : "  \($0)" }, isTool: false)
    }

    public mutating func appendThinkingSummary(_ text: String) {
        let summary = AgentTranscriptExtractor.truncateInline(text, maxLength: AntigravityTranscriptRenderer.maxThinkingSummaryLength)
        guard !summary.isEmpty else { return }
        append(["  💭 \(summary)"], isTool: false)
    }

    public mutating func appendTool(name: String, detail: String) {
        // One line with balanced parentheses and an identifier-only name, so the row always folds as
        // exactly one tool call.
        let safeName = String(name.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == ":" || $0 == "-"
        })
        let cleanDetail = AgentTranscriptExtractor.truncateInline(detail, maxLength: 60)
            .replacingOccurrences(of: "(", with: "（")
            .replacingOccurrences(of: ")", with: "）")
        append(["● \(safeName.isEmpty ? "Tool" : safeName)(\(cleanDetail))"], isTool: true)
    }

    public mutating func appendNotice(_ text: String, errorID: String? = nil) {
        let cleanLines = AgentTranscriptExtractor.splitLinesFast(text)
            .map { AgentTranscriptExtractor.truncateInline($0, maxLength: 300) }
            .filter { !$0.isEmpty }
        guard let first = cleanLines.first else { return }
        let strippedFirst = String(first.drop { $0 == "⚠" || $0 == "\u{FE0F}" || $0.isWhitespace })
        guard !strippedFirst.isEmpty else { return }
        var block = ["  ⚠ \(strippedFirst)"]
        for rest in cleanLines.dropFirst() {
            block.append("  \(rest)")
        }
        if let rawID = errorID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawID.isEmpty,
           !block.contains(where: { $0.contains(rawID) }) {
            block.append("  Error ID: \(rawID)")
        }
        append(block, isTool: false)
    }

    private mutating func append(_ block: [String], isTool: Bool) {
        guard !block.isEmpty else { return }
        if !lines.isEmpty && !(isTool && lastWasTool) {
            lines.append("")
        }
        lines.append(contentsOf: block)
        lastWasTool = isTool
    }

    /// `run_command` / `web.search` -> `RunCommand` / `WebSearch`, matching how agents label tools on screen.
    public static func upperCamel(_ name: String) -> String {
        name.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." || $0 == "/" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined()
    }

    /// Short single-line description of a tool input dictionary.
    public static func detail(name: String, input: [String: Any]?) -> String {
        let summarized = AgentTranscriptExtractor.summarizeToolInput(name: name, input: input)
        if !summarized.isEmpty { return summarized }
        guard let input else { return "" }
        return input.keys.sorted()
            .compactMap { input[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }
}

// MARK: - Antigravity CLI (`agy`): `<data>/brain/<conversation>/.system_generated/logs/transcript_full.jsonl`

public enum AntigravityTranscriptRenderer: Sendable {
    public static let defaultMaxTurns = AgentTranscriptReading.defaultMaxTurns
    public static let maxThinkingSummaryLength = 280

    public static func renderVirtualScreen(
        steps: [[String: Any]],
        maxTurns: Int = defaultMaxTurns,
        includeThinking: Bool = false
    ) -> [String] {
        AntigravityAgentAdapter().renderVirtualScreen(
            steps: steps,
            maxTurns: maxTurns,
            includeThinking: includeThinking
        )
    }

    /// Mirrors `agy`'s collapsed `▸ Thought for ...` preview by extracting the concluding
    /// paragraph of `thinking` as a single bounded line safe for Markdown cards.
    public static func thinkingSummary(from rawThinking: String, maxLength: Int = maxThinkingSummaryLength) -> String? {
        guard !rawThinking.isEmpty else { return nil }
        // Scan backwards for only the final non-empty paragraph so long multi-KB thinking traces
        // do not split and retain every preceding paragraph.
        let scalars = rawThinking.unicodeScalars
        var lineEnd = scalars.endIndex
        var reversedLines: [Substring] = []

        while lineEnd > scalars.startIndex {
            var lineStart = lineEnd
            while lineStart > scalars.startIndex {
                let prev = scalars.index(before: lineStart)
                let v = scalars[prev].value
                if v == 0x0A || v == 0x0D { break }
                lineStart = prev
            }
            let slice = rawThinking[lineStart..<lineEnd]
            let hasVisible = slice.unicodeScalars.contains { !CharacterSet.whitespaces.contains($0) }
            if hasVisible {
                reversedLines.append(slice)
            } else if !reversedLines.isEmpty {
                break
            }
            if lineStart == scalars.startIndex { break }
            let sep = scalars.index(before: lineStart)
            // Consume CRLF as a single line break.
            if scalars[sep].value == 0x0A && sep > scalars.startIndex {
                let maybeCR = scalars.index(before: sep)
                lineEnd = scalars[maybeCR].value == 0x0D ? maybeCR : sep
            } else {
                lineEnd = sep
            }
        }

        guard !reversedLines.isEmpty else { return nil }
        let lastParagraphText: String
        if reversedLines.count == 1 {
            lastParagraphText = String(reversedLines[0])
        } else {
            lastParagraphText = reversedLines.reversed().joined(separator: "\n")
        }
        var summary = AgentTranscriptExtractor.truncateInline(
            lastParagraphText,
            maxLength: maxLength
        )
        guard !summary.isEmpty else { return nil }
        if summary.filter({ $0 == "`" }).count % 2 == 1,
           let lastTick = summary.lastIndex(of: "`") {
            summary.remove(at: lastTick)
        }
        return summary
    }

    public static func render(_ steps: [[String: Any]], includeThinking: Bool = false) -> [String] {
        renderWithTurnBoundaries(steps, includeThinking: includeThinking).lines
    }

    public static func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool = false
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        var builder = AgentVirtualScreenBuilder()
        for step in steps {
            let content = (step["content"] as? String) ?? ""
            switch (step["type"] as? String) ?? "" {
            case "USER_INPUT":
                builder.appendPrompt(unwrapUserRequest(content), byteOffset: step["_fugue_byte_offset"] as? UInt64)
            case "PLANNER_RESPONSE":
                let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if includeThinking,
                   let thinking = step["thinking"] as? String,
                   let summary = thinkingSummary(from: thinking) {
                    builder.appendThinkingSummary(summary)
                }
                if !trimmedContent.isEmpty {
                    builder.appendReply(trimmedContent)
                } else if !includeThinking,
                          let thinking = step["thinking"] as? String,
                          let summary = thinkingSummary(from: thinking) {
                    builder.appendThinkingSummary(summary)
                }
                for call in (step["tool_calls"] as? [[String: Any]]) ?? [] {
                    let name = (call["name"] as? String) ?? "tool"
                    builder.appendTool(
                        name: displayName(forTool: name),
                        detail: AgentVirtualScreenBuilder.detail(name: name, input: call["args"] as? [String: Any])
                    )
                }
            case "ERROR_MESSAGE":
                builder.appendNotice(content, errorID: step["error_id"] as? String)
            default:
                continue
            }
        }
        return (builder.lines, builder.promptLineIndices, builder.promptByteOffsets)
    }

    public static func isUserTurnStart(_ step: [String: Any]) -> Bool {
        guard (step["type"] as? String) == "USER_INPUT" else { return false }
        return !unwrapUserRequest((step["content"] as? String) ?? "").isEmpty
    }

    public static func unwrapUserRequest(_ raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>"),
           let end = raw.range(of: "</USER_REQUEST>", range: start.upperBound..<raw.endIndex) {
            return String(raw[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Mirrors agy's own row labels (`● Bash(...)`, `● Read(...)`, `● Create(...)`, `● ManageTask(list)`).
    public static func displayName(forTool name: String) -> String {
        switch name {
        case "run_command": return "Bash"
        case "read_file", "view_file": return "Read"
        case "write_file", "write_to_file": return "Create"
        case "edit_file", "replace_file_content", "multi_replace_file_content": return "Edit"
        case "grep_search": return "Search"
        default: return AgentVirtualScreenBuilder.upperCamel(name)
        }
    }
}

// MARK: - Claude Code: `~/.claude/projects/<encoded cwd>/<sessionId>.jsonl`

public enum ClaudeTranscriptRenderer: Sendable {
    /// Synthetic continuation prompt Claude Code writes into `~/.claude/projects/.../*.jsonl`
    /// when auto-compaction or `/compact` summarizes prior conversation context.
    public static let compactionSummaryPrefix = "This session is being continued from a previous conversation"

    public static func isCompactionSummaryText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(compactionSummaryPrefix)
    }

    public static func isSyntheticCompactionStep(_ step: [String: Any]) -> Bool {
        if (step["isCompactSummary"] as? Bool) == true
            || (step["isVisibleInTranscriptOnly"] as? Bool) == true {
            return true
        }
        guard let message = step["message"] as? [String: Any] else { return false }
        if let text = message["content"] as? String {
            return isCompactionSummaryText(text)
        }
        if let blocks = message["content"] as? [[String: Any]] {
            for block in blocks where (block["type"] as? String) == "text" {
                if let text = block["text"] as? String, isCompactionSummaryText(text) {
                    return true
                }
            }
        }
        return false
    }

    /// The user's own prompt text, or nil for tool results, meta/sidechain/compaction entries
    /// and harness messages (`<task-notification>`, `<command-name>`, `<local-command-stdout>`, ...).
    public static func promptText(_ step: [String: Any]) -> String? {
        guard (step["type"] as? String) == "user",
              (step["isSidechain"] as? Bool) != true,
              (step["isMeta"] as? Bool) != true,
              !isSyntheticCompactionStep(step),
              step["toolUseResult"] == nil,
              let message = step["message"] as? [String: Any] else {
            return nil
        }
        let text: String
        if let string = message["content"] as? String {
            text = string
        } else if let blocks = message["content"] as? [[String: Any]] {
            guard !blocks.contains(where: { ($0["type"] as? String) == "tool_result" }) else { return nil }
            text = blocks.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<"), !isCompactionSummaryText(trimmed) else { return nil }
        return trimmed
    }

    public static func render(_ steps: [[String: Any]], includeThinking: Bool = false) -> [String] {
        renderWithTurnBoundaries(steps, includeThinking: includeThinking).lines
    }

    public static func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool = false
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        var builder = AgentVirtualScreenBuilder()
        for step in steps {
            if let prompt = promptText(step) {
                builder.appendPrompt(prompt, byteOffset: step["_fugue_byte_offset"] as? UInt64)
                continue
            }
            guard (step["type"] as? String) == "assistant",
                  (step["isSidechain"] as? Bool) != true,
                  let blocks = (step["message"] as? [String: Any])?["content"] as? [[String: Any]] else {
                continue
            }
            for block in blocks {
                switch (block["type"] as? String) ?? "" {
                case "thinking":
                    guard includeThinking,
                          let rawThinking = block["thinking"] as? String,
                          let summary = AntigravityTranscriptRenderer.thinkingSummary(from: rawThinking) else {
                        continue
                    }
                    builder.appendThinkingSummary(summary)
                case "text":
                    builder.appendReply((block["text"] as? String) ?? "")
                case "tool_use":
                    let name = (block["name"] as? String) ?? "tool"
                    builder.appendTool(name: name, detail: AgentVirtualScreenBuilder.detail(name: name, input: block["input"] as? [String: Any]))
                default:
                    continue
                }
            }
        }
        return (builder.lines, builder.promptLineIndices, builder.promptByteOffsets)
    }
}

// MARK: - Codex / TRAE: `<data>/sessions/YYYY/MM/DD/rollout-<timestamp>-<threadID>.jsonl`

public enum CodexTranscriptRenderer: Sendable {
    /// Current Codex logs one `event_msg` `item_completed` per finished item; older logs use
    /// `event_msg` `user_message`/`agent_message` plus `response_item` tool calls.
    public static func promptText(_ step: [String: Any]) -> String? {
        guard (step["type"] as? String) == "event_msg", let payload = step["payload"] as? [String: Any] else { return nil }
        let text: String
        switch (payload["type"] as? String) ?? "" {
        case "item_completed":
            guard let item = payload["item"] as? [String: Any], (item["type"] as? String) == "UserMessage" else { return nil }
            text = joinedText(item["content"])
        case "user_message":
            text = (payload["message"] as? String) ?? ""
        default:
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func reasoningSummary(from item: [String: Any]) -> String? {
        var parts: [String] = []
        if let texts = item["summary_text"] as? [String] {
            parts.append(contentsOf: texts)
        } else if let text = item["summary_text"] as? String {
            parts.append(text)
        }
        if parts.isEmpty {
            if let summaries = item["summary"] as? [[String: Any]] {
                parts.append(contentsOf: summaries.compactMap { $0["text"] as? String })
            } else if let summaries = item["summary"] as? [String] {
                parts.append(contentsOf: summaries)
            } else if let summary = item["summary"] as? String {
                parts.append(summary)
            }
        }
        if parts.isEmpty, let content = item["content"] {
            let joined = joinedText(content)
            if !joined.isEmpty {
                parts.append(joined)
            }
        }
        let combined = parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return AntigravityTranscriptRenderer.thinkingSummary(from: combined)
    }

    public static func render(_ steps: [[String: Any]], includeThinking: Bool = false) -> [String] {
        renderWithTurnBoundaries(steps, includeThinking: includeThinking).lines
    }

    public static func renderWithTurnBoundaries(
        _ steps: [[String: Any]],
        includeThinking: Bool = false
    ) -> (lines: [String], turnLineIndices: [Int], turnByteOffsets: [UInt64]) {
        let usesItemEvents = steps.contains {
            ($0["type"] as? String) == "event_msg"
                && (($0["payload"] as? [String: Any])?["type"] as? String) == "item_completed"
        }
        var builder = AgentVirtualScreenBuilder()
        for step in steps {
            guard let payload = step["payload"] as? [String: Any] else { continue }
            let recordType = (step["type"] as? String) ?? ""
            let payloadType = (payload["type"] as? String) ?? ""
            if let prompt = promptText(step),
               (usesItemEvents && payloadType == "item_completed") || (!usesItemEvents && payloadType == "user_message") {
                builder.appendPrompt(prompt, byteOffset: step["_fugue_byte_offset"] as? UInt64)
                continue
            }
            if usesItemEvents {
                guard recordType == "event_msg", payloadType == "item_completed",
                      let item = payload["item"] as? [String: Any] else { continue }
                renderItem(item, includeThinking: includeThinking, into: &builder)
            } else if recordType == "event_msg", payloadType == "agent_message" {
                builder.appendReply((payload["message"] as? String) ?? "")
            } else if recordType == "response_item" {
                renderLegacyResponseItem(payload, includeThinking: includeThinking, into: &builder)
            }
        }
        return (builder.lines, builder.promptLineIndices, builder.promptByteOffsets)
    }

    private static func renderItem(
        _ item: [String: Any],
        includeThinking: Bool,
        into builder: inout AgentVirtualScreenBuilder
    ) {
        let type = (item["type"] as? String) ?? ""
        switch type {
        case "UserMessage":
            return
        case "Reasoning":
            if includeThinking, let summary = reasoningSummary(from: item) {
                builder.appendThinkingSummary(summary)
            }
            return
        case "AgentMessage":
            builder.appendReply(joinedText(item["content"]))
        case "CommandExecution":
            builder.appendTool(name: "Bash", detail: commandText(item["command"]))
        case "FileChange":
            let paths = ((item["changes"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
            builder.appendTool(name: "Edit", detail: paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", "))
        case "McpToolCall":
            let server = (item["server"] as? String) ?? ""
            let tool = (item["tool"] as? String) ?? ""
            builder.appendTool(name: "MCP", detail: [server, tool].filter { !$0.isEmpty }.joined(separator: "."))
        case "WebSearch":
            builder.appendTool(name: "WebSearch", detail: (item["query"] as? String) ?? "")
        case "Extension":
            let action = item["action"] as? [String: Any]
            let detail = (item["query"] as? String) ?? (action?["query"] as? String) ?? ""
            builder.appendTool(name: AgentVirtualScreenBuilder.upperCamel((item["kind"] as? String) ?? "Extension"), detail: detail)
        default:
            builder.appendTool(name: type.isEmpty ? "Tool" : type, detail: "")
        }
    }

    private static func renderLegacyResponseItem(
        _ payload: [String: Any],
        includeThinking: Bool,
        into builder: inout AgentVirtualScreenBuilder
    ) {
        switch (payload["type"] as? String) ?? "" {
        case "reasoning":
            if includeThinking, let summary = reasoningSummary(from: payload) {
                builder.appendThinkingSummary(summary)
            }
        case "function_call":
            let name = (payload["name"] as? String) ?? "tool"
            let args = ((payload["arguments"] as? String)?.data(using: .utf8))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if name == "shell" || name == "exec_command" || name == "container.exec" {
                builder.appendTool(name: "Bash", detail: commandText(args?["command"] ?? args?["cmd"]))
            } else {
                builder.appendTool(name: AgentVirtualScreenBuilder.upperCamel(name), detail: AgentVirtualScreenBuilder.detail(name: name, input: args))
            }
        case "custom_tool_call":
            let name = (payload["name"] as? String) ?? "tool"
            builder.appendTool(name: name == "apply_patch" ? "Edit" : AgentVirtualScreenBuilder.upperCamel(name), detail: (payload["input"] as? String) ?? "")
        case "local_shell_call":
            builder.appendTool(name: "Bash", detail: commandText((payload["action"] as? [String: Any])?["command"]))
        default:
            return
        }
    }

    /// `["/bin/zsh", "-lc", "git status"]` -> `git status`.
    public static func commandText(_ raw: Any?) -> String {
        if let string = raw as? String { return string }
        guard let parts = raw as? [String], !parts.isEmpty else { return "" }
        if parts.count >= 3, ["-lc", "-c"].contains(parts[parts.count - 2]) {
            return parts[parts.count - 1]
        }
        return parts.joined(separator: " ")
    }

    private static func joinedText(_ content: Any?) -> String {
        if let string = content as? String { return string }
        return ((content as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

// MARK: - Antigravity SQLite user-facing errors (`step_type = 17`)

/// Reads user-facing error steps (`step_type = 17` with `should_show_user = 1` and
/// `should_show_model = 0`) from Antigravity's `conversations/<id>.db`, because `agy`
/// omits them from `transcript_full.jsonl`.
public final class AntigravityConversationErrorReader: @unchecked Sendable {
    public static let shared = AntigravityConversationErrorReader()
    private static let isRunningTests: Bool = getenv("XCTestConfigurationFilePath") != nil || NSClassFromString("XCTestCase") != nil
    public static let defaultMinRequeryInterval: TimeInterval = 2.5

    private struct CacheEntry {
        var stamp: SQLiteQueryOnlyReader.FileStamp
        var steps: [[String: Any]]
        var queriedUptime: TimeInterval
    }

    private struct CacheState {
        var cache: [String: CacheEntry] = [:]
        var cacheOrder: [String] = []
        var evictionEpoch: UInt64 = 0

        mutating func touchOrder(_ key: String) {
            if let idx = cacheOrder.firstIndex(of: key) {
                if idx != cacheOrder.count - 1 {
                    cacheOrder.remove(at: idx)
                    cacheOrder.append(key)
                }
            } else {
                cacheOrder.append(key)
            }
        }
    }

    private let cacheState = OSAllocatedUnfairLock(uncheckedState: CacheState())
    private static let maxCachedDBs = 32
    private let minRequeryInterval: TimeInterval

    public init(minRequeryInterval: TimeInterval? = nil) {
        self.minRequeryInterval = minRequeryInterval ?? (Self.isRunningTests ? 0 : Self.defaultMinRequeryInterval)
    }

    public func evict(forTranscriptURL url: URL) {
        guard let dbURL = Self.conversationDatabaseURL(forTranscriptURL: url) else { return }
        let dbPath = dbURL.path
        cacheState.withLockUnchecked { state in
            state.evictionEpoch &+= 1
            state.cache.removeValue(forKey: dbPath)
            state.cacheOrder.removeAll { $0 == dbPath }
        }
    }

    public func clear() {
        cacheState.withLockUnchecked { state in
            state.evictionEpoch &+= 1
            state.cache.removeAll()
            state.cacheOrder.removeAll()
        }
    }

    public static func conversationDatabaseURL(forTranscriptURL url: URL) -> URL? {
        let logsDir = url.deletingLastPathComponent()
        guard logsDir.lastPathComponent == "logs" else { return nil }
        let sysGenDir = logsDir.deletingLastPathComponent()
        guard sysGenDir.lastPathComponent == ".system_generated" else { return nil }
        let convDir = sysGenDir.deletingLastPathComponent()
        let conversationID = convDir.lastPathComponent
        let brainDir = convDir.deletingLastPathComponent()
        guard brainDir.lastPathComponent == "brain", !conversationID.isEmpty else { return nil }
        let dataDir = brainDir.deletingLastPathComponent()
        return dataDir
            .appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent("\(conversationID).db", isDirectory: false)
    }

    public func userErrorSteps(forTranscriptURL url: URL, bypassCooldown: Bool = false) -> [[String: Any]] {
        guard let dbURL = Self.conversationDatabaseURL(forTranscriptURL: url) else { return [] }
        let dbPath = dbURL.path
        let walPath = dbPath + "-wal"
        guard let stamp = SQLiteQueryOnlyReader.statPair(dbPath: dbPath, walPath: walPath) else {
            return []
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let cooldown = bypassCooldown ? 0 : minRequeryInterval
        let (startEpoch, hit): (UInt64, [[String: Any]]?) = cacheState.withLockUnchecked { state in
            let epoch = state.evictionEpoch
            if let entry = state.cache[dbPath] {
                if entry.stamp == stamp {
                    state.touchOrder(dbPath)
                    return (epoch, entry.steps)
                }
                if cooldown > 0 && (nowUptime - entry.queriedUptime) < cooldown {
                    state.touchOrder(dbPath)
                    return (epoch, entry.steps)
                }
            }
            return (epoch, nil)
        }
        if let hit {
            return hit
        }

        let loaded = Self.queryUserErrorSteps(dbPath: dbPath)
        let queriedAt = ProcessInfo.processInfo.systemUptime

        cacheState.withLockUnchecked { state in
            if state.evictionEpoch == startEpoch {
                state.cache[dbPath] = CacheEntry(stamp: stamp, steps: loaded, queriedUptime: queriedAt)
                state.touchOrder(dbPath)
                while state.cache.count > Self.maxCachedDBs, let evicted = state.cacheOrder.first {
                    state.cacheOrder.removeFirst()
                    state.cache.removeValue(forKey: evicted)
                }
            }
        }

        return loaded
    }

    private static func queryUserErrorSteps(dbPath: String) -> [[String: Any]] {
        SQLiteQueryOnlyReader.withConnection(dbPath: dbPath) { db in
            let sql = "SELECT idx, step_payload FROM steps WHERE step_type = 17 ORDER BY idx ASC;"
            return SQLiteQueryOnlyReader.withStatement(db, sql: sql) { stmt in
                var steps: [[String: Any]] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let idx = Int(sqlite3_column_int64(stmt, 0))
                    let payload = SQLiteQueryOnlyReader.columnBlob(stmt, index: 1)
                    if let decoded = decodeUserFacingError(stepIndex: idx, payload: payload) {
                        steps.append(decoded)
                    }
                }
                return steps
            }
        } ?? []
    }

    public static func decodeUserFacingError(stepIndex: Int, payload: Data) -> [String: Any]? {
        let topFields = ProtobufWireScanner.scanLenient(payload)
        guard let messageData = topFields.bytes[24]?.last else { return nil }
        let msgFields = ProtobufWireScanner.scanLenient(messageData)

        let shouldShowModel = (msgFields.varints[4] ?? []).contains { $0 != 0 }
        let shouldShowUser = (msgFields.varints[5] ?? []).contains { $0 != 0 }
        guard shouldShowUser && !shouldShowModel else { return nil }

        guard let detailData = msgFields.bytes[3]?.last else { return nil }
        let detailFields = ProtobufWireScanner.scanLenient(detailData)

        let userMessage = detailFields.bytes[1]?.last.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let shortError = detailFields.bytes[2]?.last.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let errorID = detailFields.bytes[6]?.last.flatMap { String(data: $0, encoding: .utf8) } ?? ""

        let cleanUser = userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanShort = shortError.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if cleanUser == "Agent execution terminated due to error." && !cleanShort.isEmpty {
            body = "\(cleanUser)\n\(cleanShort)"
        } else if !cleanUser.isEmpty {
            body = cleanUser
        } else {
            body = cleanShort
        }
        guard !body.isEmpty else { return nil }

        return [
            "step_index": stepIndex,
            "type": "ERROR_MESSAGE",
            "content": body,
            "error_id": errorID.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
    }
}

// MARK: - Incremental reader

/// Incrementally tails agent transcript logs (only new bytes are parsed on each tick) and caches the
/// rendered virtual screen and latest-turn summary per file with bounded LRU eviction.
public final class AgentTranscriptTailReader: @unchecked Sendable {
    public static let shared = AgentTranscriptTailReader()
    public static let defaultMaxCachedSessions = 24
    public static let defaultMaxStepsPerTurn = 512
    public static let defaultMaxRetainedStepBytes = 512 * 1024
    private static let summaryQuietThresholdSeconds: TimeInterval = 10.0

    private struct FileStamp: Equatable {
        var inode: UInt64
        var size: UInt64
        var mtimeSec: Int
        var mtimeNsec: Int

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(mtimeSec) + Double(mtimeNsec) / 1_000_000_000.0)
        }
    }

    private struct CachedSummary {
        var isQuiet: Bool
        var value: AgentTrackATranscript?
    }

    private struct State {
        var inode: UInt64 = 0
        var mtimeSec: Int = 0
        var mtimeNsec: Int = 0
        var offset: UInt64 = 0
        var remainder = Data()
        var remainderStartOffset: UInt64 = 0
        var skippingOversizedLine = false
        var steps: [[String: Any]] = []
        var mergedSteps: [[String: Any]] = []
        var lines: [String] = []
        var renderedTurnStartOffsets: [UInt64] = []
        var renderedTurnStartLineIndices: [Int] = []
        var renderedMaxTurns: Int = 0
        var renderedIncludeThinking: Bool = false
        var keptMaxTurns: Int = 0
        var didTrimTurns: Bool = false
        var startedFromFileStart: Bool = true
        var dbErrorSignature: [Int] = []
        var cachedSummary: CachedSummary?
        var revision: UInt64 = 0
    }

    private struct CacheStore {
        var states: [String: State] = [:]
        var lruOrder: [String] = []
        var evictionEpoch: UInt64 = 0

        mutating func touchLRU(_ path: String) {
            if let idx = lruOrder.firstIndex(of: path) {
                if idx != lruOrder.count - 1 {
                    lruOrder.remove(at: idx)
                    lruOrder.append(path)
                }
            } else {
                lruOrder.append(path)
            }
        }

        mutating func store(_ state: State, for path: String, maxSessions: Int) {
            states[path] = state
            touchLRU(path)
            while states.count > maxSessions, let evicted = lruOrder.first {
                lruOrder.removeFirst()
                states.removeValue(forKey: evicted)
            }
        }
    }

    private let cacheStore = OSAllocatedUnfairLock(uncheckedState: CacheStore())
    private let maxCachedSessions: Int
    private let maxStepsPerTurn: Int
    private let maxRetainedStepBytes: Int
    private static let maxInitialReadBytes: UInt64 = 8 * 1024 * 1024
    /// Chunk size for incremental reads so huge bursts never allocate unbounded memory in one shot.
    private static let maxIncrementalReadChunkBytes = 256 * 1024
    /// Request snapshots and tool outputs can be megabytes; prompts, replies and tool calls never are.
    private static let maxParsedLineBytes = 1024 * 1024

    public init(
        maxCachedSessions: Int = AgentTranscriptTailReader.defaultMaxCachedSessions,
        maxStepsPerTurn: Int = AgentTranscriptTailReader.defaultMaxStepsPerTurn,
        maxRetainedStepBytes: Int = AgentTranscriptTailReader.defaultMaxRetainedStepBytes
    ) {
        self.maxCachedSessions = max(1, maxCachedSessions)
        self.maxStepsPerTurn = max(2, maxStepsPerTurn)
        self.maxRetainedStepBytes = max(1024, maxRetainedStepBytes)
    }

    public var cachedSessionCount: Int {
        cacheStore.withLockUnchecked { $0.states.count }
    }

    /// Diagnostic helper for tests to verify retained step count stays bounded.
    public func cachedStepCount(for path: String) -> Int? {
        cacheStore.withLockUnchecked { $0.states[path]?.steps.count }
    }

    public func evict(path: String) {
        cacheStore.withLockUnchecked { store in
            store.evictionEpoch &+= 1
            store.states.removeValue(forKey: path)
            store.lruOrder.removeAll { $0 == path }
        }
        CursorChatStoreReader.shared.evict(path: path)
        AntigravityConversationErrorReader.shared.evict(forTranscriptURL: URL(fileURLWithPath: path))
    }

    public func clear() {
        cacheStore.withLockUnchecked { store in
            store.evictionEpoch &+= 1
            store.states.removeAll()
            store.lruOrder.removeAll()
        }
        if self === Self.shared {
            CursorChatStoreReader.shared.clear()
            AntigravityConversationErrorReader.shared.clear()
        }
    }

    /// Evicts the oldest cached transcript states down to `maxCount` under memory pressure or backgrounding.
    public func trimToRecent(maxCount: Int) {
        let keep = max(0, maxCount)
        cacheStore.withLockUnchecked { store in
            guard store.states.count > keep else { return }
            store.evictionEpoch &+= 1
            while store.states.count > keep, let evicted = store.lruOrder.first {
                store.lruOrder.removeFirst()
                store.states.removeValue(forKey: evicted)
            }
        }
    }

    public func read(
        _ location: AgentSessionLocation,
        maxTurns: Int = AgentTranscriptReading.defaultMaxTurns,
        includeSummary: Bool = true,
        includeThinking: Bool = false
    ) -> AgentTranscriptReading? {
        let adapter = location.agent.adapter
        if adapter.transcriptStorage == .cursorChatStore {
            return CursorChatStoreReader.shared.reading(
                at: location.url,
                maxTurns: maxTurns,
                includeSummary: includeSummary,
                includeThinking: includeThinking,
                adapter: adapter
            )
        }
        guard let result = tailAndRead(
            at: location.url,
            agent: location.agent,
            maxTurns: maxTurns,
            includeSummary: includeSummary,
            includeThinking: includeThinking
        ) else {
            return nil
        }
        return result
    }

    /// The virtual screen of the record at `url` (tests and callers that already know the file).
    public func virtualScreen(at url: URL, agent: CodingAgent, includeThinking: Bool = false) -> [String]? {
        read(
            AgentSessionLocation(agent: agent, sessionID: url.deletingLastPathComponent().lastPathComponent, url: url),
            includeSummary: false,
            includeThinking: includeThinking
        )?.lines
    }

    /// Returns `(inode, size)` for a transcript file on disk using the same `fstatat` call as `read(...)`.
    public static func fileInodeAndSize(atPath path: String) -> (inode: UInt64, size: UInt64)? {
        guard let stamp = statFile(path) else { return nil }
        return (stamp.inode, stamp.size)
    }

    /// Lightweight `fstatat` revision stamp for any Track A transcript location (JSONL or Cursor SQLite + WAL).
    public static func fileStamp(for location: AgentSessionLocation) -> AgentTranscriptFileStamp? {
        if location.agent.adapter.transcriptStorage == .cursorChatStore {
            let path = location.url.path
            return SQLiteQueryOnlyReader.statPair(dbPath: path, walPath: path + "-wal")
                .map(AgentTranscriptFileStamp.init(sqliteStamp:))
        }
        return statFile(location.url.path).map {
            AgentTranscriptFileStamp(
                inode: $0.inode,
                size: $0.size,
                mtimeSec: $0.mtimeSec,
                mtimeNsec: $0.mtimeNsec
            )
        }
    }

    private static func statFile(_ path: String) -> FileStamp? {
        var st = Darwin.stat()
        guard Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 else { return nil }
        return FileStamp(
            inode: UInt64(st.st_ino),
            size: UInt64(max(0, st.st_size)),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    private static func statFileDescriptor(_ fd: Int32) -> FileStamp? {
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        return FileStamp(
            inode: UInt64(st.st_ino),
            size: UInt64(max(0, st.st_size)),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }

    /// Reads new bytes incrementally (in bounded chunks, outside lock), updates the bounded LRU
    /// cache, and returns rendered lines + (optionally cached) latest-turn summary.
    private func tailAndRead(
        at url: URL,
        agent: CodingAgent,
        maxTurns: Int,
        includeSummary: Bool,
        includeThinking: Bool
    ) -> AgentTranscriptReading? {
        let path = url.path
        let adapter = agent.adapter
        guard let initialStamp = Self.statFile(path) else { return nil }
        var effectiveStamp = initialStamp
        var modifiedAt = effectiveStamp.modifiedAt
        var fileAgeSeconds = max(0, Date().timeIntervalSince(modifiedAt))
        var isQuiet = fileAgeSeconds >= Self.summaryQuietThresholdSeconds

        // Query Antigravity's SQLite error store outside the tail-reader lock.
        // Bypass the WAL-churn cooldown whenever turn completion/summary is requested or the log went quiet.
        let dbErrorSteps = agent == .agy
            ? AntigravityConversationErrorReader.shared.userErrorSteps(
                forTranscriptURL: url,
                bypassCooldown: includeSummary || isQuiet
            )
            : []
        let dbErrorSig = dbErrorSteps.compactMap { $0["step_index"] as? Int }

        enum FastPathLookup {
            case ready(AgentTranscriptReading)
            case recomputeSummary(
                lines: [String],
                steps: [[String: Any]],
                inode: UInt64,
                offset: UInt64,
                turnOffsets: [UInt64],
                turnLineIndices: [Int],
                revision: UInt64,
                epoch: UInt64
            )
            case slowPath(existing: State?, startEpoch: UInt64, startRevision: UInt64)
        }

        // Fast-path cache lookup under lock.
        let initialModifiedAt = modifiedAt
        let initialIsQuiet = isQuiet
        let initialFileStamp = AgentTranscriptFileStamp(
            inode: initialStamp.inode,
            size: initialStamp.size,
            mtimeSec: initialStamp.mtimeSec,
            mtimeNsec: initialStamp.mtimeNsec
        )
        let lookup: FastPathLookup = cacheStore.withLockUnchecked { store in
            let startEpoch = store.evictionEpoch
            let existingState = store.states[path]
            let startRevision = existingState?.revision ?? 0
            if let existing = existingState,
               existing.inode == initialStamp.inode,
               existing.offset == initialStamp.size,
               existing.mtimeSec == initialStamp.mtimeSec,
               existing.mtimeNsec == initialStamp.mtimeNsec,
               existing.dbErrorSignature == dbErrorSig,
               existing.renderedMaxTurns == maxTurns,
               existing.renderedIncludeThinking == includeThinking {
                store.touchLRU(path)
                if !includeSummary {
                    return .ready(AgentTranscriptReading(
                        lines: existing.lines,
                        summary: nil,
                        modifiedAt: initialModifiedAt,
                        fileInode: existing.inode,
                        committedOffset: existing.offset,
                        fileStamp: initialFileStamp,
                        renderedTurnStartOffsets: existing.renderedTurnStartOffsets,
                        renderedTurnStartLineIndices: existing.renderedTurnStartLineIndices
                    ))
                }
                if let cachedSummary = existing.cachedSummary, cachedSummary.isQuiet == initialIsQuiet {
                    return .ready(AgentTranscriptReading(
                        lines: existing.lines,
                        summary: cachedSummary.value,
                        modifiedAt: initialModifiedAt,
                        fileInode: existing.inode,
                        committedOffset: existing.offset,
                        fileStamp: initialFileStamp,
                        renderedTurnStartOffsets: existing.renderedTurnStartOffsets,
                        renderedTurnStartLineIndices: existing.renderedTurnStartLineIndices
                    ))
                }
                return .recomputeSummary(
                    lines: existing.lines,
                    steps: existing.mergedSteps,
                    inode: existing.inode,
                    offset: existing.offset,
                    turnOffsets: existing.renderedTurnStartOffsets,
                    turnLineIndices: existing.renderedTurnStartLineIndices,
                    revision: existing.revision,
                    epoch: startEpoch
                )
            }
            return .slowPath(existing: existingState, startEpoch: startEpoch, startRevision: startRevision)
        }

        let existingState: State?
        let startEpoch: UInt64
        let startRevision: UInt64
        switch lookup {
        case .ready(let reading):
            return reading
        case .recomputeSummary(let lines, let stepsForSummary, let inode, let offset, let turnOffsets, let turnLineIndices, let revision, let epoch):
            let computedSummary = adapter.summarizeLatestTurn(stepsForSummary, fileAgeSeconds: fileAgeSeconds)
            cacheStore.withLockUnchecked { store in
                if store.evictionEpoch == epoch, var latest = store.states[path], latest.revision == revision {
                    latest.cachedSummary = CachedSummary(isQuiet: initialIsQuiet, value: computedSummary)
                    store.states[path] = latest
                }
            }
            return AgentTranscriptReading(
                lines: lines,
                summary: computedSummary,
                modifiedAt: initialModifiedAt,
                fileInode: inode,
                committedOffset: offset,
                fileStamp: initialFileStamp,
                renderedTurnStartOffsets: turnOffsets,
                renderedTurnStartLineIndices: turnLineIndices
            )
        case .slowPath(let existing, let epoch, let revision):
            existingState = existing
            startEpoch = epoch
            startRevision = revision
        }

        // Slow path: perform file I/O, JSON parsing, rendering, and optional summary outside the lock.
        var state = existingState ?? State()
        let needsReset = existingState == nil
            || effectiveStamp.size < state.offset
            || (state.inode != 0 && state.inode != effectiveStamp.inode)
            || (maxTurns > state.keptMaxTurns && state.offset > 0 && (state.didTrimTurns || !state.startedFromFileStart))
        if needsReset {
            state = State()
        }

        let effectiveKeepTurns = max(maxTurns, state.keptMaxTurns)
        var stepsChanged = needsReset || existingState == nil

        if effectiveStamp.size > state.offset {
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: url)
            } catch {
                AgentLogger.trackA.warning("Track A open failed agent=\(agent.rawValue, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                return nil
            }
            defer { try? handle.close() }
            if let fdStamp = Self.statFileDescriptor(handle.fileDescriptor) {
                effectiveStamp = fdStamp
                modifiedAt = effectiveStamp.modifiedAt
                fileAgeSeconds = max(0, Date().timeIntervalSince(modifiedAt))
                isQuiet = fileAgeSeconds >= Self.summaryQuietThresholdSeconds
                if effectiveStamp.size < state.offset || (state.inode != 0 && state.inode != effectiveStamp.inode) {
                    state = State()
                    stepsChanged = true
                }
            }
            let actualSize = effectiveStamp.size

            var skipFirstPartialLine = false
            if state.offset == 0 && actualSize > Self.maxInitialReadBytes {
                state.offset = actualSize - Self.maxInitialReadBytes
                state.startedFromFileStart = false
                skipFirstPartialLine = true
            }
            do {
                try handle.seek(toOffset: state.offset)
            } catch {
                AgentLogger.trackA.warning("Track A seek failed agent=\(agent.rawValue, privacy: .public) offset=\(state.offset) error=\(error.localizedDescription, privacy: .public)")
                return nil
            }

            var remainder = state.remainder
            var remainderStartOffset = state.remainderStartOffset
            var skippingOversized = state.skippingOversizedLine
            var remaining = actualSize > state.offset ? (actualSize - state.offset) : 0
            let highWaterStepLimit = max(256, maxStepsPerTurn * max(1, effectiveKeepTurns) * 4)

            func appendReducedStep(_ reducedStep: [String: Any], lineStartOffset: UInt64) {
                switch agent {
                case .agy:
                    // Non-rendered `GENERIC`/`SYSTEM_MESSAGE`/`CHECKPOINT` records synthesize index-only
                    // `["step_index": N]` placeholders. Once `state.steps` already holds an earlier step,
                    // extra placeholders add no ordering/minIndex information for `mergeSteps` and must not
                    // consume per-turn step budget or evict real `PLANNER_RESPONSE` steps.
                    if reducedStep["type"] == nil && !state.steps.isEmpty {
                        return
                    }
                case .claude:
                    // A synthetic `toolUseResult` marker only affects `summarizeClaude` while it is the
                    // trailing step; once any subsequent step arrives it has no rendering or summary effect.
                    if let previous = state.steps.last,
                       (previous["type"] as? String) == "user",
                       previous["toolUseResult"] != nil {
                        state.steps.removeLast()
                    }
                default:
                    break
                }
                if adapter.isUserTurnStart(reducedStep) {
                    var tagged = reducedStep
                    tagged["_fugue_byte_offset"] = lineStartOffset
                    state.steps.append(tagged)
                } else {
                    state.steps.append(reducedStep)
                }
            }

            func processLine(_ lineData: Data, lineStartOffset: UInt64) {
                guard !lineData.isEmpty, lineData.count <= Self.maxParsedLineBytes else { return }
                switch Self.preFilterJSONLLine(lineData, for: agent) {
                case .skip:
                    return
                case .synthetic(let reducedStep):
                    appendReducedStep(reducedStep, lineStartOffset: lineStartOffset)
                case .parseJSON:
                    autoreleasepool {
                        if let rawStep = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                           let reducedStep = Self.reduceStep(rawStep, for: agent) {
                            appendReducedStep(reducedStep, lineStartOffset: lineStartOffset)
                        }
                    }
                }
            }

            while remaining > 0 {
                let didHitEOF: Bool = autoreleasepool {
                    let chunkLen = Int(min(remaining, UInt64(Self.maxIncrementalReadChunkBytes)))
                    let chunkBaseOffset = state.offset
                    let chunk = handle.readData(ofLength: chunkLen)
                    guard !chunk.isEmpty else { return true }
                    remaining -= UInt64(chunk.count)
                    state.offset += UInt64(chunk.count)

                    var chunkStart = chunk.startIndex
                    if skippingOversized {
                        if let newline = chunk[chunkStart...].firstIndex(of: 0x0A) {
                            chunkStart = chunk.index(after: newline)
                            skippingOversized = false
                        } else {
                            return false
                        }
                    }
                    if skipFirstPartialLine {
                        if let newline = chunk[chunkStart...].firstIndex(of: 0x0A) {
                            chunkStart = chunk.index(after: newline)
                            skipFirstPartialLine = false
                        } else {
                            return false
                        }
                    }

                    // Complete any partial line carried over from the previous chunk without copying the whole chunk.
                    if !remainder.isEmpty && chunkStart < chunk.endIndex {
                        if let newline = chunk[chunkStart...].firstIndex(of: 0x0A) {
                            let partLen = chunk.distance(from: chunkStart, to: newline)
                            if remainder.count + partLen <= Self.maxParsedLineBytes {
                                remainder.append(chunk[chunkStart..<newline])
                                processLine(remainder, lineStartOffset: remainderStartOffset)
                            }
                            remainder.removeAll(keepingCapacity: true)
                            chunkStart = chunk.index(after: newline)
                        } else {
                            let partLen = chunk.distance(from: chunkStart, to: chunk.endIndex)
                            if remainder.count + partLen > Self.maxParsedLineBytes {
                                remainder.removeAll(keepingCapacity: false)
                                skippingOversized = true
                            } else {
                                remainder.append(chunk[chunkStart...])
                            }
                            return false
                        }
                    }

                    // Scan complete lines directly inside `chunk` with zero intermediate buffer copy.
                    while chunkStart < chunk.endIndex,
                          let newline = chunk[chunkStart...].firstIndex(of: 0x0A) {
                        let lineOffset = chunkBaseOffset + UInt64(chunk.distance(from: chunk.startIndex, to: chunkStart))
                        let lineSlice = chunk[chunkStart..<newline]
                        chunkStart = chunk.index(after: newline)
                        processLine(lineSlice, lineStartOffset: lineOffset)
                    }

                    // Save only the trailing incomplete fragment after the last newline.
                    if chunkStart < chunk.endIndex {
                        let trailingCount = chunk.distance(from: chunkStart, to: chunk.endIndex)
                        if trailingCount > Self.maxParsedLineBytes {
                            remainder.removeAll(keepingCapacity: false)
                            skippingOversized = true
                        } else {
                            if remainder.isEmpty {
                                remainderStartOffset = chunkBaseOffset + UInt64(chunk.distance(from: chunk.startIndex, to: chunkStart))
                            }
                            remainder.append(chunk[chunkStart...])
                        }
                    }

                    // Safety valve for pathological multi-megabyte bursts with thousands of tiny lines;
                    // normal scans trim once after the loop finishes.
                    if state.steps.count > highWaterStepLimit {
                        if Self.trimTurns(
                            &state.steps,
                            adapter: adapter,
                            maxTurns: effectiveKeepTurns,
                            maxStepsPerTurn: maxStepsPerTurn,
                            maxRetainedBytes: maxRetainedStepBytes
                        ) {
                            state.didTrimTurns = true
                        }
                    }
                    return false
                }
                if didHitEOF { break }
            }

            if Self.trimTurns(
                &state.steps,
                adapter: adapter,
                maxTurns: effectiveKeepTurns,
                maxStepsPerTurn: maxStepsPerTurn,
                maxRetainedBytes: maxRetainedStepBytes
            ) {
                state.didTrimTurns = true
            }

            state.remainder = remainder
            state.remainderStartOffset = remainderStartOffset
            state.skippingOversizedLine = skippingOversized
            stepsChanged = true
        }

        if stepsChanged || state.dbErrorSignature != dbErrorSig {
            state.mergedSteps = Self.mergeSteps(jsonlSteps: state.steps, dbErrorSteps: dbErrorSteps)
            let rendered = adapter.renderVirtualScreenWithTurnBoundaries(
                steps: state.mergedSteps,
                maxTurns: maxTurns,
                includeThinking: includeThinking
            )
            state.lines = rendered.lines
            state.renderedTurnStartLineIndices = rendered.turnLineIndices
            state.renderedTurnStartOffsets = rendered.turnByteOffsets
            state.dbErrorSignature = dbErrorSig
            state.cachedSummary = nil
            state.revision &+= 1
        } else if state.renderedMaxTurns != maxTurns || state.renderedIncludeThinking != includeThinking {
            let rendered = adapter.renderVirtualScreenWithTurnBoundaries(
                steps: state.mergedSteps,
                maxTurns: maxTurns,
                includeThinking: includeThinking
            )
            state.lines = rendered.lines
            state.renderedTurnStartLineIndices = rendered.turnLineIndices
            state.renderedTurnStartOffsets = rendered.turnByteOffsets
        }

        state.inode = effectiveStamp.inode
        state.mtimeSec = effectiveStamp.mtimeSec
        state.mtimeNsec = effectiveStamp.mtimeNsec
        state.renderedMaxTurns = maxTurns
        state.renderedIncludeThinking = includeThinking
        state.keptMaxTurns = effectiveKeepTurns

        let summary: AgentTrackATranscript?
        if includeSummary {
            if let cached = state.cachedSummary, cached.isQuiet == isQuiet {
                summary = cached.value
            } else {
                let computed = adapter.summarizeLatestTurn(state.mergedSteps, fileAgeSeconds: fileAgeSeconds)
                state.cachedSummary = CachedSummary(isQuiet: isQuiet, value: computed)
                summary = computed
            }
        } else {
            summary = nil
        }

        let finalState = state
        cacheStore.withLockUnchecked { store in
            let shouldStore: Bool
            if store.evictionEpoch != startEpoch {
                shouldStore = false
            } else if let current = store.states[path], current.revision != startRevision {
                if finalState.inode == current.inode {
                    shouldStore = finalState.offset > current.offset
                } else {
                    shouldStore = (finalState.mtimeSec, finalState.mtimeNsec) > (current.mtimeSec, current.mtimeNsec)
                }
            } else {
                shouldStore = true
            }
            if shouldStore {
                store.store(finalState, for: path, maxSessions: maxCachedSessions)
            }
        }

        return AgentTranscriptReading(
            lines: state.lines,
            summary: summary,
            modifiedAt: modifiedAt,
            fileInode: state.inode,
            committedOffset: state.offset,
            fileStamp: AgentTranscriptFileStamp(
                inode: effectiveStamp.inode,
                size: effectiveStamp.size,
                mtimeSec: effectiveStamp.mtimeSec,
                mtimeNsec: effectiveStamp.mtimeNsec
            ),
            renderedTurnStartOffsets: state.renderedTurnStartOffsets,
            renderedTurnStartLineIndices: state.renderedTurnStartLineIndices
        )
    }

    // MARK: - Zero-Allocation JSONL Line Pre-Filter

    public enum PreFilterDecision {
        case skip
        case synthetic([String: Any])
        case parseJSON
    }

    /// Inspects top-level JSON fields directly on raw UTF-8 bytes before invoking `JSONSerialization`
    /// so bulky ignored lines (`progress`, `file-history-snapshot`, `function_call_output`, `GENERIC`
    /// tool outputs, `token_count`, etc.) never allocate Objective-C dictionaries/arrays.
    public static func preFilterJSONLLine(_ lineData: Data, for agent: CodingAgent) -> PreFilterDecision {
        guard agent == .claude || agent == .agy || agent == .codex || agent == .traex else {
            return .parseJSON
        }
        return lineData.withUnsafeBytes { rawBuffer -> PreFilterDecision in
            let ptr = rawBuffer.bindMemory(to: UInt8.self)
            let count = ptr.count
            var i = 0

            @inline(__always)
            func skipWS(_ idx: inout Int) {
                while idx < count {
                    let b = ptr[idx]
                    if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                        idx += 1
                    } else {
                        break
                    }
                }
            }

            enum ScannedString {
                case plain(Range<Int>)
                case escaped
                case invalid
            }

            func scanString(_ idx: inout Int) -> ScannedString {
                guard idx < count, ptr[idx] == 0x22 else { return .invalid }
                idx += 1
                let start = idx
                var hasEscape = false
                while idx < count {
                    let b = ptr[idx]
                    if b == 0x5C {
                        hasEscape = true
                        idx += 2
                        continue
                    }
                    if b == 0x22 {
                        let end = idx
                        idx += 1
                        return hasEscape ? .escaped : .plain(start..<end)
                    }
                    idx += 1
                }
                return .invalid
            }

            func skipValue(_ idx: inout Int) -> Bool {
                skipWS(&idx)
                guard idx < count else { return false }
                let first = ptr[idx]
                if first == 0x22 {
                    switch scanString(&idx) {
                    case .plain, .escaped: return true
                    case .invalid: return false
                    }
                }
                if first == 0x7B || first == 0x5B {
                    var depth = 0
                    while idx < count {
                        let b = ptr[idx]
                        if b == 0x22 {
                            switch scanString(&idx) {
                            case .plain, .escaped: continue
                            case .invalid: return false
                            }
                        } else if b == 0x7B || b == 0x5B {
                            depth += 1
                            idx += 1
                        } else if b == 0x7D || b == 0x5D {
                            depth -= 1
                            idx += 1
                            if depth == 0 { return true }
                        } else {
                            idx += 1
                        }
                    }
                    return false
                }
                let start = idx
                while idx < count {
                    let b = ptr[idx]
                    if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                        break
                    }
                    idx += 1
                }
                return idx > start
            }

            func scanInt(_ idx: inout Int) -> Int? {
                skipWS(&idx)
                guard idx < count else { return nil }
                var negative = false
                if ptr[idx] == 0x2D {
                    negative = true
                    idx += 1
                }
                let start = idx
                var value = 0
                while idx < count {
                    let b = ptr[idx]
                    if b >= 0x30 && b <= 0x39 {
                        let digit = Int(b - 0x30)
                        let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
                        let (sum, overflow2) = mul.addingReportingOverflow(digit)
                        if overflow1 || overflow2 { return nil }
                        value = sum
                        idx += 1
                    } else if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                        break
                    } else {
                        return nil
                    }
                }
                guard idx > start else { return nil }
                return negative ? -value : value
            }

            @inline(__always)
            func matches(_ range: Range<Int>, _ literal: StaticString) -> Bool {
                let len = literal.utf8CodeUnitCount
                guard range.count == len else { return false }
                return literal.withUTF8Buffer { lit in
                    for offset in 0..<len {
                        if ptr[range.lowerBound + offset] != lit[offset] {
                            return false
                        }
                    }
                    return true
                }
            }

            @inline(__always)
            func scanLiteralTrue(_ idx: inout Int) -> Bool {
                guard idx + 4 <= count,
                      ptr[idx] == 0x74,     // t
                      ptr[idx + 1] == 0x72, // r
                      ptr[idx + 2] == 0x75, // u
                      ptr[idx + 3] == 0x65  // e
                else { return false }
                let after = idx + 4
                if after < count {
                    let b = ptr[after]
                    guard b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A else {
                        return false
                    }
                }
                idx = after
                return true
            }

            skipWS(&i)
            guard i < count, ptr[i] == 0x7B else { return .skip }
            i += 1

            var topType: Range<Int>?
            var topSubtype: Range<Int>?
            var hasToolUseResult = false
            var isCompactOrTranscriptOnly = false
            var stepIndex: Int?
            var sawPayloadObject = false
            var closedPayload = false
            var closedTopObject = false
            var payloadType: Range<Int>?
            var payloadOperation: Range<Int>?

            while i < count {
                skipWS(&i)
                guard i < count else { return .parseJSON }
                if ptr[i] == 0x7D {
                    closedTopObject = true
                    i += 1
                    break
                }
                if ptr[i] == 0x2C {
                    i += 1
                    continue
                }
                let keyRange: Range<Int>
                switch scanString(&i) {
                case .plain(let r): keyRange = r
                case .escaped, .invalid: return .parseJSON
                }
                skipWS(&i)
                guard i < count, ptr[i] == 0x3A else { return .parseJSON }
                i += 1
                skipWS(&i)

                if matches(keyRange, "type") {
                    switch scanString(&i) {
                    case .plain(let r): topType = r
                    case .escaped: return .parseJSON
                    case .invalid:
                        guard skipValue(&i) else { return .parseJSON }
                    }
                } else if agent == .claude && matches(keyRange, "subtype") {
                    switch scanString(&i) {
                    case .plain(let r): topSubtype = r
                    case .escaped: return .parseJSON
                    case .invalid:
                        guard skipValue(&i) else { return .parseJSON }
                    }
                } else if agent == .claude && matches(keyRange, "toolUseResult") {
                    hasToolUseResult = true
                    guard skipValue(&i) else { return .parseJSON }
                } else if agent == .claude && (matches(keyRange, "isCompactSummary") || matches(keyRange, "isVisibleInTranscriptOnly")) {
                    if scanLiteralTrue(&i) {
                        isCompactOrTranscriptOnly = true
                    } else {
                        guard skipValue(&i) else { return .parseJSON }
                    }
                } else if agent == .agy && matches(keyRange, "step_index") {
                    let saved = i
                    if let parsed = scanInt(&i) {
                        stepIndex = parsed
                    } else {
                        i = saved
                        guard skipValue(&i) else { return .parseJSON }
                    }
                } else if (agent == .codex || agent == .traex) && matches(keyRange, "payload") {
                    if i < count && ptr[i] == 0x7B {
                        sawPayloadObject = true
                        closedPayload = false
                        i += 1
                        while i < count {
                            skipWS(&i)
                            guard i < count else { return .parseJSON }
                            if ptr[i] == 0x7D {
                                closedPayload = true
                                i += 1
                                break
                            }
                            if ptr[i] == 0x2C {
                                i += 1
                                continue
                            }
                            let pKey: Range<Int>
                            switch scanString(&i) {
                            case .plain(let r): pKey = r
                            case .escaped, .invalid: return .parseJSON
                            }
                            skipWS(&i)
                            guard i < count, ptr[i] == 0x3A else { return .parseJSON }
                            i += 1
                            skipWS(&i)
                            if matches(pKey, "type") {
                                switch scanString(&i) {
                                case .plain(let r): payloadType = r
                                case .escaped: return .parseJSON
                                case .invalid:
                                    guard skipValue(&i) else { return .parseJSON }
                                }
                            } else if matches(pKey, "operation") {
                                switch scanString(&i) {
                                case .plain(let r): payloadOperation = r
                                case .escaped: return .parseJSON
                                case .invalid:
                                    guard skipValue(&i) else { return .parseJSON }
                                }
                            } else {
                                guard skipValue(&i) else { return .parseJSON }
                            }
                        }
                        guard closedPayload else { return .parseJSON }
                    } else {
                        guard skipValue(&i) else { return .parseJSON }
                    }
                } else {
                    guard skipValue(&i) else { return .parseJSON }
                }
            }
            guard closedTopObject else { return .parseJSON }
            skipWS(&i)
            guard i == count else { return .parseJSON }

            switch agent {
            case .claude:
                guard let topType else { return .skip }
                if matches(topType, "user") {
                    if isCompactOrTranscriptOnly {
                        return .skip
                    }
                    return hasToolUseResult
                        ? .synthetic(["type": "user", "toolUseResult": true])
                        : .parseJSON
                }
                if matches(topType, "assistant") {
                    return .parseJSON
                }
                if matches(topType, "result") {
                    return .synthetic(["type": "result"])
                }
                if matches(topType, "system") {
                    if let topSubtype {
                        if matches(topSubtype, "turn_duration") {
                            return .synthetic(["type": "system", "subtype": "turn_duration"])
                        }
                        if matches(topSubtype, "stop_hook_summary") {
                            return .synthetic(["type": "system", "subtype": "stop_hook_summary"])
                        }
                    }
                    return .skip
                }
                return .skip

            case .agy:
                if let topType,
                   matches(topType, "USER_INPUT")
                    || matches(topType, "PLANNER_RESPONSE")
                    || matches(topType, "ERROR_MESSAGE") {
                    return .parseJSON
                }
                if let stepIndex {
                    return .synthetic(["step_index": stepIndex])
                }
                return .skip

            case .codex, .traex:
                guard let topType else { return .skip }
                if matches(topType, "event_msg") {
                    guard sawPayloadObject, let payloadType else { return .skip }
                    if matches(payloadType, "task_started") {
                        return .synthetic(["type": "event_msg", "payload": ["type": "task_started"]])
                    }
                    if matches(payloadType, "turn_started") {
                        return .synthetic(["type": "event_msg", "payload": ["type": "turn_started"]])
                    }
                    if matches(payloadType, "item_completed")
                        || matches(payloadType, "user_message")
                        || matches(payloadType, "agent_message")
                        || matches(payloadType, "task_complete")
                        || matches(payloadType, "turn_complete")
                        || matches(payloadType, "turn_aborted") {
                        return .parseJSON
                    }
                    return .skip
                }
                if matches(topType, "response_item") {
                    guard sawPayloadObject, let payloadType else { return .skip }
                    if matches(payloadType, "function_call")
                        || matches(payloadType, "custom_tool_call")
                        || matches(payloadType, "local_shell_call")
                        || matches(payloadType, "message")
                        || matches(payloadType, "reasoning") {
                        return .parseJSON
                    }
                    return .skip
                }
                if matches(topType, "history_mutation") {
                    guard sawPayloadObject else { return .parseJSON }
                    if let payloadOperation, matches(payloadOperation, "append") {
                        return .parseJSON
                    }
                    return .skip
                }
                return .skip

            default:
                return .parseJSON
            }
        }
    }

    // MARK: - Turn Trimming & Per-Turn Step/Byte Capping

    /// Trims `steps` to the last `maxTurns` user turns and bounds each turn to at most
    /// `maxStepsPerTurn` steps and `maxRetainedBytes` total estimated bytes across retained turns,
    /// always keeping each turn's user prompt and most recent steps.
    /// Returns `true` when older turns were dropped.
    @discardableResult
    public static func trimTurns(
        _ steps: inout [[String: Any]],
        adapter: CodingAgentAdapter,
        maxTurns: Int,
        maxStepsPerTurn: Int = defaultMaxStepsPerTurn,
        maxRetainedBytes: Int = defaultMaxRetainedStepBytes
    ) -> Bool {
        guard !steps.isEmpty else { return false }
        let turnLimit = max(1, maxTurns)
        let stepLimit = max(1, maxStepsPerTurn)
        let byteLimit = max(1024, maxRetainedBytes)
        var didDropTurns = false
        var turnStarts = steps.indices.filter { adapter.isUserTurnStart(steps[$0]) }
        if turnStarts.count > turnLimit {
            let cut = turnStarts[turnStarts.count - turnLimit]
            steps.removeFirst(cut)
            didDropTurns = true
            turnStarts = steps.indices.filter { adapter.isUserTurnStart(steps[$0]) }
        }

        // Build per-turn (plus optional leading orphan) slices and cap each slice's step count & byte budget.
        var segmentRanges: [(range: Range<Int>, hasUserPromptHead: Bool)] = []
        if turnStarts.isEmpty {
            segmentRanges.append((0..<steps.count, false))
        } else {
            if turnStarts[0] > 0 {
                segmentRanges.append((0..<turnStarts[0], false))
            }
            for i in turnStarts.indices {
                let start = turnStarts[i]
                let end = (i + 1 < turnStarts.count) ? turnStarts[i + 1] : steps.count
                segmentRanges.append((start..<end, true))
            }
        }

        let perTurnByteBudget = max(1024, byteLimit / max(1, segmentRanges.count))
        var needsRebuild = false
        for seg in segmentRanges {
            if seg.range.count > stepLimit {
                needsRebuild = true
                break
            }
        }

        var totalBytes = 0
        var stepSizes: [Int] = []
        if !needsRebuild {
            stepSizes.reserveCapacity(steps.count)
            for step in steps {
                let size = estimatedStepBytes(step)
                stepSizes.append(size)
                totalBytes += size
            }
            if totalBytes > byteLimit {
                needsRebuild = true
            }
        }
        guard needsRebuild else { return didDropTurns }

        if stepSizes.isEmpty {
            stepSizes.reserveCapacity(steps.count)
            for step in steps {
                stepSizes.append(estimatedStepBytes(step))
            }
        }

        var bounded: [[String: Any]] = []
        bounded.reserveCapacity(min(steps.count, stepLimit * max(1, segmentRanges.count)))

        for seg in segmentRanges {
            let start = seg.range.lowerBound
            let end = seg.range.upperBound
            guard start < end else { continue }
            if seg.hasUserPromptHead {
                let headBytes = stepSizes[start]
                let tailStartLimit = start + 1
                let maxTailCount = max(1, stepLimit - 1)
                let tailByteLimit = max(512, perTurnByteBudget - headBytes)
                var keepFrom = end
                var keptCount = 0
                var keptBytes = 0
                var cursor = end - 1
                while cursor >= tailStartLimit && keptCount < maxTailCount {
                    let s = stepSizes[cursor]
                    if keptCount > 0 && keptBytes + s > tailByteLimit {
                        break
                    }
                    keptBytes += s
                    keptCount += 1
                    keepFrom = cursor
                    cursor -= 1
                }
                bounded.append(steps[start])
                if keepFrom < end {
                    bounded.append(contentsOf: steps[keepFrom..<end])
                }
            } else {
                var keepFrom = end
                var keptCount = 0
                var keptBytes = 0
                var cursor = end - 1
                while cursor >= start && keptCount < stepLimit {
                    let s = stepSizes[cursor]
                    if keptCount > 0 && keptBytes + s > perTurnByteBudget {
                        break
                    }
                    keptBytes += s
                    keptCount += 1
                    keepFrom = cursor
                    cursor -= 1
                }
                if keepFrom < end {
                    bounded.append(contentsOf: steps[keepFrom..<end])
                }
            }
        }

        steps = bounded
        return didDropTurns
    }

    public static func estimatedStepBytes(_ value: Any) -> Int {
        if let str = value as? String {
            return str.utf8.count + 16
        }
        if let dict = value as? [String: Any] {
            var total = 32
            for (k, v) in dict {
                total += k.utf8.count + estimatedStepBytes(v)
            }
            return total
        }
        if let arr = value as? [Any] {
            var total = 24
            for elem in arr {
                total += estimatedStepBytes(elem)
            }
            return total
        }
        return 16
    }

    /// Delegates per-agent transcript step reduction to the canonical `CodingAgentAdapter`.
    public static func reduceStep(_ step: [String: Any], for agent: CodingAgent) -> [String: Any]? {
        agent.adapter.reduceStep(step)
    }

    /// Linear two-pointer merge of `dbErrorSteps` into `jsonlSteps` by `step_index` in O(S + E log E),
    /// preserving exact placement even when `jsonlSteps` contains entries without `step_index`.
    public static func mergeSteps(
        jsonlSteps: [[String: Any]],
        dbErrorSteps: [[String: Any]]
    ) -> [[String: Any]] {
        guard !dbErrorSteps.isEmpty else { return jsonlSteps }
        var existingIndices = Set<Int>()
        existingIndices.reserveCapacity(jsonlSteps.count)
        var minIndex: Int?
        for step in jsonlSteps {
            if let idx = step["step_index"] as? Int {
                existingIndices.insert(idx)
                if let currentMin = minIndex {
                    if idx < currentMin { minIndex = idx }
                } else {
                    minIndex = idx
                }
            }
        }
        let lowerBound = minIndex ?? 0
        let extras = dbErrorSteps.filter {
            guard let idx = $0["step_index"] as? Int else { return false }
            return idx >= lowerBound && !existingIndices.contains(idx)
        }
        guard !extras.isEmpty else { return jsonlSteps }

        let sortedExtras = extras.sorted {
            (($0["step_index"] as? Int) ?? 0) < (($1["step_index"] as? Int) ?? 0)
        }

        // Because `firstIndex { step_index > extraIdx }` is monotonically non-decreasing in `extraIdx`,
        // a single linear pass over `jsonlSteps` reproduces exact insertion order in O(S + E log E)
        // even when `jsonlSteps` contains unindexed or out-of-order entries.
        var merged: [[String: Any]] = []
        merged.reserveCapacity(jsonlSteps.count + sortedExtras.count)
        var extraCursor = 0

        for step in jsonlSteps {
            if let stepIdx = step["step_index"] as? Int {
                while extraCursor < sortedExtras.count,
                      let extraIdx = sortedExtras[extraCursor]["step_index"] as? Int,
                      stepIdx > extraIdx {
                    merged.append(sortedExtras[extraCursor])
                    extraCursor += 1
                }
            }
            merged.append(step)
        }
        if extraCursor < sortedExtras.count {
            merged.append(contentsOf: sortedExtras[extraCursor...])
        }
        return merged
    }
}
