import Foundation
import FugueStatusGlyphs

// MARK: - Wire Protocol Frame (12-byte Little-Endian Header matching fugue-protocol)

public enum DeckFrameKind: UInt8, Sendable {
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

public struct DeckWireFrame: Sendable {
    public static let protocolVersion: UInt8 = 1
    public static let headerLength = 12
    public static let maxPayloadLength = 32 * 1024 * 1024

    public var kind: DeckFrameKind
    public var flags: UInt16
    public var streamID: UInt32
    public var payload: Data

    public init(kind: DeckFrameKind, flags: UInt16 = 0, streamID: UInt32 = 0, payload: Data) {
        self.kind = kind
        self.flags = flags
        self.streamID = streamID
        self.payload = payload
    }

    public func encode() -> Data {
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

    public static func decode(_ raw: Data) -> DeckWireFrame? {
        guard raw.count >= headerLength else { return nil }
        return raw.withUnsafeBytes { ptr -> DeckWireFrame? in
            guard let base = ptr.baseAddress else { return nil }
            let version = base.load(fromByteOffset: 0, as: UInt8.self)
            guard version == protocolVersion else { return nil }
            let rawKind = base.load(fromByteOffset: 1, as: UInt8.self)
            guard let kind = DeckFrameKind(rawValue: rawKind) else { return nil }
            let flags = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            let streamID = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let len = Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            guard len >= 0, len <= maxPayloadLength, raw.count >= headerLength + len else { return nil }
            let payload = raw.subdata(in: headerLength..<(headerLength + len))
            return DeckWireFrame(kind: kind, flags: flags, streamID: streamID, payload: payload)
        }
    }

    /// A frame from its 12-byte header and the payload read after it (the reader of a socket).
    init?(header: [UInt8], payload: Data) {
        guard header.count >= Self.headerLength, header[0] == Self.protocolVersion,
              let kind = DeckFrameKind(rawValue: header[1]) else { return nil }
        let (flags, streamID, len) = header.withUnsafeBytes { ptr in
            (UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 2, as: UInt16.self)),
             UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
             Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self))))
        }
        guard len == payload.count else { return nil }
        self.init(kind: kind, flags: flags, streamID: streamID, payload: payload)
    }

    /// Unpacks an 8-byte little-endian sequence number + raw bytes from a `ptyOutput` frame.
    public func unpackPtyOutput() -> (seq: UInt64, data: Data)? {
        guard kind == .ptyOutput, payload.count >= 8 else { return nil }
        let seq = payload.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
        }
        return (seq, payload.subdata(in: 8..<payload.count))
    }
}

// MARK: - Server Snapshot DTOs

public struct DeckProgramStatus: Codable, Equatable, Sendable {
    public var id: String
    public var state: Int
    public var kind: Int
    public var progress: Int
    public var app: String
    public var message: String
    public var title: String
    public var updated_at_ms: Int64
    /// Some client has shown the report (fugue-server keeps it for all of them: a Fugue tab on
    /// screen, a conversation read here); nil from a server or Fugue that predates it.
    public var seen: Bool? = nil
}

extension DeckBlockSnapshot {
    /// Whether every done, blocked and error report of the terminal has been shown on some client;
    /// nil when it has none, or when its server does not say.
    public var attentionReportsSeen: Bool? {
        let reports = statuses.values.filter { (2...4).contains($0.state) }
        guard !reports.isEmpty, reports.allSatisfy({ $0.seen != nil }) else { return nil }
        return reports.allSatisfy { $0.seen == true }
    }

    /// The agent's own state from the program status it reports, nil when it reports none.
    ///
    /// Claude Code keeps reporting "working" after a turn when work it started in the background
    /// goes on (a `run_in_background` shell, a Monitor): its main record then says "1 shell still
    /// running" (or is done, idle or gone) and each such task has a record of its own. That is not
    /// the agent working; it waits for the user, and `backgroundTasks` lists what runs.
    public var statusActivity: DeckActivityState? {
        guard !statuses.isEmpty else { return nil }
        let onlyBackground = backgroundWork?.phase == .turnEnded
        let app = statuses[""]?.app
        var states = Set<Int>()
        for (id, status) in statuses {
            if onlyBackground && status.state == 1 && (id.isEmpty || app == nil || status.app == app) { continue }
            states.insert(status.state)
        }
        if states.contains(3) { return .waiting_for_user }
        if states.contains(4) { return .error }
        if states.contains(1) { return .working }
        if states.contains(2) { return .done }
        // Only "idle" records: nothing to go on, as before (the screen decides).
        return onlyBackground ? .idle : nil
    }

    /// Work the agent left running in the background after its turn, oldest first.
    public var backgroundTasks: [DeckProgramStatus] {
        guard backgroundWork?.phase == .turnEnded else { return [] }
        let main = statuses[""]
        let tasks = statuses
            .filter { !$0.key.isEmpty && $0.value.state == 1 && (main == nil || $0.value.app == main?.app) }
            .map(\.value)
            .sorted { ($0.updated_at_ms, $0.id) < ($1.updated_at_ms, $1.id) }
        if tasks.isEmpty, let main {
            // Only the count is known ("1 shell still running").
            return [DeckProgramStatus(id: "", state: 1, kind: 0, progress: 0, app: main.app, message: main.message, title: main.message, updated_at_ms: main.updated_at_ms)]
        }
        return tasks
    }
}

public struct DeckBlockSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var block_id: String
    public var window_id: String
    public var session_id: String
    public var title: String
    public var label: String?
    public var program_name: String
    public var cwd: String
    public var cols: UInt16
    public var rows: UInt16
    public var pid: Int32
    public var foreground_group: Int32
    public var starting: Bool
    /// The program's exit code once it ended; -1 is unknown (a program handed from one PTY holder
    /// to another, or adopted after a crash of the server, ends without its status being seen).
    public var exited: Int?

    /// Whether exit code `code` says the program failed: not 0, and not -1 (unknown).
    public static func exitedWithError(_ code: Int) -> Bool { code != 0 && code != -1 }
    public var output_seq: UInt64
    public var statuses: [String: DeckProgramStatus]
    /// The terminal's activity as its fugue-server resolves it (server-state design 1.1); nil
    /// from a server (or a Fugue) that does not publish it, whose terminals Deck reads as before.
    public var activity: DeckServerActivity? = nil
    /// The `features` of the server running the terminal, as Fugue lists them per block (`[]`:
    /// a server that lists none; nil: Fugue runs the pane itself, or does not know yet).
    public var server_features: [String]? = nil
    /// The coding agent the server says runs in the terminal (contract C1, `agent_meta.v1`):
    /// `claude`, `codex`, `traex`, `agy`, `cursor`, `grok`, `gemini`; nil for none.
    public var agent: String? = nil
    /// The agent conversation's title as the server resolves it (C1); nil when unknown.
    public var agent_title: String? = nil
    /// The registered command its agent runs on, or was to run on (`agent_commands.v1`).
    public var agent_command: DeckBlockAgentCommand? = nil
    /// Its agent is on another account or provider than the usual one, whose quota the server
    /// tells (`agent_commands.v1`); absent for the usual one.
    public var own_account: Bool? = nil

    public var id: String { block_id }

    /// Whether the terminal's server names its agent itself (`agent_meta.v1`): then `agent` is
    /// the answer, nil meaning none, and Deck does not guess from the program and title.
    public var serverNamesAgent: Bool {
        server_features?.contains(DeckServerFeatureName.agentMeta) == true
    }

    /// Deck's name for a canonical agent id of the server (C1).
    public static func agentDisplayName(canonical id: String) -> String? {
        switch id.lowercased() {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "traex", "trae": return "TRAE"
        case "agy": return "Antigravity"
        case "cursor": return "Cursor"
        // A process literally named `grok`. "Grok Build" is Cursor's CLI, which the server names `cursor`.
        case "grok": return "Grok"
        case "gemini": return "Gemini"
        default: return nil
        }
    }

    /// Whether Deck renders this terminal's state from its server: it carries `activity`, and
    /// its server, when Fugue names its features, lists `activity.v1`.
    public var publishesActivity: Bool {
        guard activity != nil else { return false }
        return server_features.map { $0.contains(DeckServerFeature.activity) } ?? true
    }

    public var displayName: String {
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return label
        }
        // The conversation's title as the server resolves it (C1), over the terminal's own title.
        if let agentTitle = agent_title?.trimmingCharacters(in: .whitespacesAndNewlines), !agentTitle.isEmpty {
            return agentTitle
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Codex titles a conversation that has no name yet with its thread id: not a name.
        if DeckLocalTrackAReader.codexThreadIDPrefix(inTitle: cleanTitle) != nil {
            return detectedAgentName ?? "Codex"
        }
        // On a registered command a tab has no label of Deck's: its agent's name until it has a title.
        if agent_command != nil, cleanTitle.isEmpty || cleanTitle == program_name {
            return detectedAgentName ?? program_name
        }
        if !cleanTitle.isEmpty {
            // Avoid verbose shell prompts like "user@host: /very/long/path" when program_name is clearer
            if cleanTitle.contains("@") && cleanTitle.contains(":") && !program_name.isEmpty {
                let lastDir = URL(fileURLWithPath: cwd).lastPathComponent
                return lastDir.isEmpty ? program_name : "\(program_name) · \(lastDir)"
            }
            return cleanTitle
        }
        return program_name.isEmpty ? "shell" : program_name
    }

    /// Recognized coding agent name when this block is actively running an Agent (`nil` for zsh/bash/exited/plain commands).
    public var detectedAgentName: String? {
        guard exited == nil else { return nil }
        if serverNamesAgent {
            return agent.flatMap { Self.agentDisplayName(canonical: $0) }
        }
        return DeckTranscriptFallback.detectedKnownAgent(
            programName: program_name,
            title: title,
            statuses: statuses,
            activityAgent: activity?.agent
        )
    }

    /// The agent's name for reading its conversation: the recognised agent (fugue-server's
    /// `agent` when it names one), else what the program and title say. fugue-server reports raw
    /// process names (Claude Code's is its version, "2.1.345"; Cursor's agent is "node"), so the
    /// program name alone misses them.
    public var agentName: String {
        detectedAgentName ?? DeckTranscriptFallback.detectAgentName(programName: program_name, title: title)
    }

    /// True only when this block is currently in an active coding Agent state.
    public var isActiveAgent: Bool {
        detectedAgentName != nil
    }
}

public struct DeckWindowSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var window_id: String
    public var session_id: String
    public var label: String
    public var focused_block_id: String
    public var blocks: [DeckBlockSnapshot]
    /// Set on the entries of a tab split into several agent panes: the tab's own id in Fugue.
    /// Each pane is an entry of its own (one conversation each), the first keeping the tab's id,
    /// the others `<tab id>#<pane id>`.
    public var fugue_window_id: String? = nil
    /// Whether the tab is muted in Fugue (its tab menu's Mute Tab); nil from a Fugue that does not
    /// report it.
    public var muted: Bool? = nil
    /// Whether Fugue's tab menu offers Copy Web Shell Link for the tab (Fugue's Web Shell is on);
    /// nil from a Fugue that does not report it.
    public var web_shell: Bool? = nil
    /// The tab's activity, the rollup over its terminals (fugue-server's window `activity`,
    /// Fugue's `window_activity`); nil when not published.
    public var activity: DeckWindowActivity? = nil

    public var id: String { window_id }

    /// The tab's id in Fugue, for what Deck asks of Fugue (rename, switch the agent).
    public var fugueWindowID: String { fugue_window_id ?? window_id }

    /// One agent pane of a split tab.
    public var isSplitPane: Bool { fugue_window_id != nil }

    /// The tab's id in Fugue for a Deck window id, the id of a split pane's entry included.
    public static func fugueWindowID(fromDeckID id: String) -> String {
        guard let cut = id.firstIndex(of: "#") else { return id }
        return String(id[..<cut])
    }

    /// The tab as Deck lists it: itself, or, split into two or more agent panes, one entry per
    /// agent pane, all under the tab's name. Deck showed only the focused pane's agent before.
    public func splitIntoAgentPanes() -> [DeckWindowSnapshot] {
        let agents = blocks.filter(\.isActiveAgent)
        guard agents.count >= 2 else { return [self] }
        return agents.enumerated().map { index, block in
            var pane = self
            pane.window_id = index == 0 ? window_id : "\(window_id)#\(block.block_id)"
            pane.focused_block_id = block.block_id
            pane.blocks = [block]
            pane.fugue_window_id = window_id
            // A pane is a conversation of its own: its state is its terminal's, not the tab's.
            pane.activity = nil
            return pane
        }
    }

    /// The terminal whose server activity the tab's row shows: the one the server's rollup
    /// took the tab's state from (an agent beats a shell; server-state design D2), else the
    /// agent's, else the focused one.
    public var activityBlock: DeckBlockSnapshot? {
        if let best = activity?.block_id_of_best, let block = blocks.first(where: { $0.block_id == best }),
           block.activity != nil {
            return block
        }
        return activeAgentBlock ?? focusedBlock
    }

    public var focusedBlock: DeckBlockSnapshot? {
        blocks.first(where: { $0.block_id == focused_block_id }) ?? blocks.first
    }

    /// Returns the focused block if it is an active Agent, otherwise the first active Agent block in this window.
    public var activeAgentBlock: DeckBlockSnapshot? {
        if let focused = focusedBlock, focused.isActiveAgent {
            return focused
        }
        return blocks.first(where: \.isActiveAgent)
    }

    public var hasActiveAgent: Bool {
        activeAgentBlock != nil
    }

    public var displayLabel: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (activeAgentBlock ?? focusedBlock)?.displayName ?? "Thread"
    }
}

public struct DeckSessionSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var session_id: String
    public var label: String
    public var cwd: String
    public var active_window_id: String?
    public var revision: UInt64
    public var windows: [DeckWindowSnapshot]
    /// The remote host Fugue runs this session on (its `RemoteHostManager` record), when Fugue
    /// lists it: nil for a session on this Mac and for a session a Fugue server lists itself.
    public var host_id: String?
    public var host_name: String?
    /// The `features` of the fugue-server running the session (`activity.v1`, …), when known.
    public var server_features: [String]? = nil

    public var id: String { session_id }

    public var displayName: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? session_id : trimmed
    }

    /// The Terminal session Fugue Agents files the conversations it starts in: labelled "Fugue
    /// Agents", or "Deck" when an earlier version (Fugue Deck) made it.
    public var isDeckManagedSession: Bool {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return [DeckStore.deckTerminalSessionLabel, DeckStore.legacyDeckTerminalSessionLabel]
            .contains { name.caseInsensitiveCompare($0) == .orderedSame }
    }

    /// Returns a session containing only windows currently in an active Agent state,
    /// or `nil` if the session has no active Agents (e.g. only bash/zsh shells).
    /// The session with its agent windows only (`launched`: windows Deck started an agent in,
    /// shown before the agent is seen running), nil when none.
    public func filteredForAgents(alsoShowing launched: [String: DeckLaunchedAgentWindow] = [:]) -> DeckSessionSnapshot? {
        filteredForAgents(alsoShowing: launched, isAgent: \.hasActiveAgent)
    }

    /// `filteredForAgents(alsoShowing:)` with `isAgent` telling `hasActiveAgent` (the store's
    /// `DeckRowMemo` knows it for each unchanged tab).
    func filteredForAgents(alsoShowing launched: [String: DeckLaunchedAgentWindow],
                           isAgent: (DeckWindowSnapshot) -> Bool) -> DeckSessionSnapshot? {
        let agentWindows = windows.filter { isAgent($0) || launched[$0.fugueWindowID] != nil }
        guard !agentWindows.isEmpty else { return nil }
        var copy = self
        copy.windows = agentWindows
        if let active = copy.active_window_id,
           !agentWindows.contains(where: { $0.window_id == active }) {
            copy.active_window_id = agentWindows.first?.window_id
        }
        return copy
    }
}

public struct DeckServerStateSnapshot: Codable, Equatable, Sendable {
    public var `protocol`: UInt32
    public var server_pid: UInt32
    public var version: String
    public var sessions: [DeckSessionSnapshot]
}

// MARK: - Structured Transcript & Git Diff DTOs (matching fugue-server `block.transcript` & `block.git_status`)

public enum DeckActivityState: String, Codable, Equatable, Sendable {
    case idle
    case working
    case waiting_for_user
    case done
    case error

    public var displayLabel: String {
        switch self {
        case .idle: return "Idle"
        case .working: return "Working"
        case .waiting_for_user: return "Waiting for approval"
        case .done: return "Done"
        case .error: return "Error"
        }
    }
}

public enum DeckTurnKind: String, Codable, Equatable, Sendable {
    case user
    case assistant
    case command
    case system
    /// A neutral marker in the conversation, such as an interrupted turn. (A compaction is not
    /// one: the answer before and after it reads as one.)
    case notice
}

public struct DeckToolSummary: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var detail: String
    public var output: String?
    public var exitCode: Int?
    public var durationMs: Int?
    public var filePaths: [String]?
    /// The tool reported failure (Claude Code's `is_error`, a failed Codex patch).
    public var isError: Bool?
    /// The files an edit tool changed, as diffs.
    public var fileChanges: [DeckToolFileChange]?
    /// A to-do list the agent wrote.
    public var todos: [DeckToolTodo]?
    /// What the agent said the call is for (Bash's description), shown on hover.
    public var hint: String?
    /// A short account of the result: "L1–120", "12 个文件".
    public var resultSummary: String?
    /// Where a subagent this call started logs its own conversation (a file on this Mac).
    public var subagentLog: String?

    public var id: String { "\(name):\(detail)" }

    public var displayName: String {
        switch name {
        case "run_command": return "Bash"
        case "read_file", "view_file": return "Read"
        case "write_file", "write_to_file": return "Create"
        case "edit_file", "replace_file_content", "multi_replace_file_content", "MultiEdit": return "Edit"
        case "grep_search", "find_by_name": return "Search"
        case "TodoWrite": return "Todo"
        case "Task": return "Agent"
        default:
            // MCP tools are named mcp__<server>__<tool>.
            if name.hasPrefix("mcp__") {
                let parts = name.dropFirst(5).components(separatedBy: "__")
                return parts.count >= 2 ? "\(parts[0]) · \(parts.dropFirst().joined(separator: "__"))" : String(name.dropFirst(5))
            }
            return name
        }
    }

    /// The detail is a path to a file: shown as its name, with the folder dimmed.
    public var detailIsFilePath: Bool {
        ["Read", "Edit", "MultiEdit", "Write", "NotebookEdit", "read_file", "view_file", "write_file",
         "write_to_file", "edit_file", "replace_file_content", "multi_replace_file_content"].contains(name)
            && !detail.contains("\n") && !detail.isEmpty
    }

    public init(
        name: String,
        detail: String = "",
        output: String? = nil,
        exitCode: Int? = nil,
        durationMs: Int? = nil,
        filePaths: [String]? = nil,
        fileChanges: [DeckToolFileChange]? = nil,
        isError: Bool? = nil
    ) {
        self.name = name
        self.detail = detail
        self.output = output
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.filePaths = filePaths
        self.fileChanges = fileChanges
        self.isError = isError
    }

    public var sfSymbol: String {
        let low = name.lowercased()
        if name.hasPrefix("mcp__") || name.hasPrefix("mcp_") { return "puzzlepiece.extension" }
        switch name {
        case "TaskStop", "KillShell": return "stop.circle"
        case "REPL": return "chevron.left.forwardslash.chevron.right"
        case "Poll", "Monitor", "ScheduleWakeup", "swarm_wait": return "clock"
        case "Skill": return "book"
        case "SendMessage", "send_message", "post_message": return "paperplane"
        case "AskUserQuestion", "ask_question", "question": return "questionmark.bubble"
        case "Goal", "CreateGoal", "UpdateGoal": return "target"
        case "Agent", "Task", "invoke_subagent", "manage_subagents", "swarm", "spawnAgent", "collabAgentToolCall": return "sparkles"
        case "ImageView", "imageView", "view_image": return "photo"
        default: break
        }
        if low == "todowrite" || low.contains("plan") { return "checklist" }
        if low.contains("bash") || low.contains("ran") || low.contains("command") || low.contains("shell") {
            return "terminal"
        }
        if low == "write" || low.contains("create") || low.contains("write_") {
            return "doc.badge.plus"
        }
        if low.contains("edit") || low.contains("write") || low.contains("patch") || low.contains("created") {
            return "pencil.line"
        }
        if low.contains("web") || low.contains("fetch") {
            return "globe"
        }
        if low == "read" || low.contains("read_file") || low.contains("view_file") {
            return "doc.text"
        }
        if low.contains("read") || low.contains("explore") || low.contains("search") || low.contains("grep") || low.contains("glob") {
            return "magnifyingglass"
        }
        if low.contains("agent") || low.contains("task") || low.contains("subagent") {
            return "sparkles"
        }
        return "wrench.and.screwdriver"
    }
}

public enum DeckTimelineStepKind: String, Codable, Equatable, Sendable {
    case thinking
    case tool
    case commentary
    case text
}

public struct DeckTimelineStep: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: DeckTimelineStepKind
    public var text: String?
    public var tool: DeckToolSummary?
    public var itemID: String?

    public init(
        id: String,
        kind: DeckTimelineStepKind,
        text: String? = nil,
        tool: DeckToolSummary? = nil,
        itemID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.tool = tool
        self.itemID = itemID
    }
}

public struct DeckTranscriptTurn: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var kind: DeckTurnKind
    public var text: String
    public var thinking: String?
    public var tools: [DeckToolSummary]
    public var steps: [DeckTimelineStep]
    /// What a command printed: a slash command's result ("Set model to …").
    public var output: String?
    /// The model that wrote an answer, as the agent logged it ("claude-opus-5-5").
    public var model: String?
    /// The reasoning effort it was written with ("high"), when the agent logs it.
    public var effort: String?
    /// Images a user's prompt carried (pasted into the agent or Deck's composer): their hash
    /// and size, the bytes are read when shown (`DeckTurnImages`).
    public var images: [DeckTurnImage] = []
    /// Where the turn's first record is in the agent's log (for Cursor's store, the turn's place
    /// in the chat): where reading earlier records stops
    /// (`DeckStructuredTranscript.earlier_offset`). `at` in a server's reading of the log; never
    /// encoded.
    public var logOffset: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case id, kind, text, thinking, tools, steps, output, model, effort, images, at
    }

    public init(
        id: String,
        kind: DeckTurnKind,
        text: String,
        thinking: String? = nil,
        tools: [DeckToolSummary] = [],
        steps: [DeckTimelineStep] = [],
        output: String? = nil,
        images: [DeckTurnImage] = []
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.thinking = thinking
        self.tools = tools
        self.steps = steps
        self.output = output
        self.images = images
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(DeckTurnKind.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        thinking = try container.decodeIfPresent(String.self, forKey: .thinking)
        tools = try container.decodeIfPresent([DeckToolSummary].self, forKey: .tools) ?? []
        steps = try container.decodeIfPresent([DeckTimelineStep].self, forKey: .steps) ?? []
        output = try container.decodeIfPresent(String.self, forKey: .output)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        images = try container.decodeIfPresent([DeckTurnImage].self, forKey: .images) ?? []
        logOffset = try container.decodeIfPresent(Int.self, forKey: .at)
        // A server leaves out what the steps repeat.
        if !steps.isEmpty, !container.contains(.tools) { fillFromSteps() }
    }

    /// `tools` and `thinking` as the turn's steps have them.
    mutating func fillFromSteps() {
        tools = steps.filter { $0.kind == .tool }.compactMap(\.tool)
        let thoughts = steps.filter { $0.kind == .thinking }.compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        thinking = thoughts.isEmpty ? nil : DeckLocalTrackAReader.truncate(thoughts.joined(separator: "\n\n"), maxChars: 4000)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(thinking, forKey: .thinking)
        try container.encode(tools, forKey: .tools)
        try container.encode(steps, forKey: .steps)
        try container.encodeIfPresent(output, forKey: .output)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(effort, forKey: .effort)
        if !images.isEmpty { try container.encode(images, forKey: .images) }
    }

    /// Chronological steps for UI rendering. Uses recorded `steps` when present,
    /// otherwise synthesizes `[thinking?, tool..., text?]` from legacy payloads.
    public var resolvedSteps: [DeckTimelineStep] {
        if !steps.isEmpty {
            return steps
        }
        var out: [DeckTimelineStep] = []
        if let thinking, !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(DeckTimelineStep(id: "\(id)-synth-think", kind: .thinking, text: thinking))
        }
        for (idx, t) in tools.enumerated() {
            out.append(DeckTimelineStep(id: "\(id)-synth-tool-\(idx)", kind: .tool, tool: t))
        }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(DeckTimelineStep(id: "\(id)-synth-text", kind: .text, text: text))
        }
        return out
    }
}

public struct DeckApprovalChoice: Codable, Equatable, Sendable, Identifiable {
    public var label: String
    public var sequence: String
    public var is_primary: Bool
    public var is_danger: Bool

    public var id: String { "\(label):\(sequence)" }
}

public struct DeckApprovalPrompt: Codable, Equatable, Sendable {
    public var message: String
    public var choices: [DeckApprovalChoice]
}

/// The latest question of Claude Code's side chat (`/btw`) and its answer, as Claude Code 2.1.354
/// logs them (`DeckLocalTrackAReader.ClaudeLogFold`): no part of the conversation's turns.
public struct DeckSideChat: Codable, Equatable, Sendable {
    public var question: String
    /// Markdown; empty when the question got none.
    public var answer: String
    /// Questions the side chat holds, this one the last.
    public var count: Int
    /// The user wrote in the conversation again after it.
    public var followed: Bool

    public init(question: String, answer: String, count: Int, followed: Bool) {
        self.question = question
        self.answer = answer
        self.count = count
        self.followed = followed
    }

    /// The same exchange, whatever was written in the conversation since.
    func isSameExchange(as other: DeckSideChat?) -> Bool {
        guard let other else { return false }
        return question == other.question && answer == other.answer && count == other.count
    }
}

public struct DeckStructuredTranscript: Codable, Equatable, Sendable {
    public var agent_name: String
    public var activity: DeckActivityState
    public var source: String
    public var source_path: String?
    /// The conversation's id where it is not read from a log: the thread of a Codex/TRAE CLI on
    /// the server's app-server. Optional on the wire: a server older than the field leaves it out.
    public var conversation_id: String? = nil
    public var approval: DeckApprovalPrompt?
    public var turns: [DeckTranscriptTurn]
    /// The end of the terminal's screen; empty when the server sent none.
    public var viewport_tail: String
    /// A question Claude Code asks in the terminal (AskUserQuestion) and nobody answered yet.
    /// Optional on the wire: a server older than the field leaves it out.
    public var pending_question: DeckClaudePendingQuestion? = nil
    /// Whether the agent's own turn is over while work it started runs on (Claude Code's
    /// "Waiting for N background agents to finish"), by its log and screen; nil when unknown.
    /// See `DeckBackgroundWork.refined(ownTurnOver:)`.
    public var own_turn_over: Bool? = nil
    /// A screen the agent shows before it takes prompts (trust this folder, hooks to review, an
    /// update), read off the terminal by Deck. Never on the wire from a server.
    public var interstitial: DeckAgentInterstitial? = nil
    /// Active, paused, or completed `/goal` state (Cursor CLI `CreateGoal` / `UpdateGoal`).
    public var goal_state: DeckGoalState? = nil
    /// The conversation has more before its first turn than is shown: the reader reads the end
    /// of the agent's log (a few MB, the latest turns). The value is where the first turn
    /// shown starts in the log, where "加载更早的记录" reads back from; nil when the turns
    /// shown start at the conversation's start, or the server gave only a summary
    /// (`block.transcript`).
    public var earlier_offset: Int? = nil
    /// Earlier records were loaded at the reader's request: the turns shown are all kept
    /// through refreshes, however many (`DeckStore.keepingEarlierTurns`).
    public var earlier_loaded: Bool? = nil
    /// The latest question asked in Claude Code's side chat (`/btw`) and its answer, from its log.
    /// Optional on the wire: a server older than the field leaves it out.
    public var side_chat: DeckSideChat? = nil
    /// The agent's background work laid out by the server that read the log; nil for a log on this
    /// Mac, whose subagents Deck looks up itself.
    var background: DeckServedBackground? = nil

    public var sourceDisplayLabel: String {
        switch source {
        case "app_server_codex": return "Codex"
        case "app_server_traex": return "TRAE"
        case "track_a_claude": return "Track A · Claude JSONL"
        case "track_a_codex": return "Track A · Codex JSONL"
        case "track_a_antigravity": return "Track A · Antigravity JSONL"
        case "track_a_antigravity_db": return "Track A · SQLite"
        case "track_a_cursor": return "Track A · Cursor SQLite"
        default: return "Track B · Terminal"
        }
    }
}

extension DeckStructuredTranscript {
    public init(from decoder: Decoder) throws {
        try self.init(from: decoder, turns: nil)
    }

    /// - Parameter given: the turns, when the decoder's are not whole turns
    ///   (`DeckServedTranscriptPatch`).
    init(from decoder: Decoder, turns given: [DeckTranscriptTurn]?) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent_name = try c.decode(String.self, forKey: .agent_name)
        activity = try c.decode(DeckActivityState.self, forKey: .activity)
        source = try c.decode(String.self, forKey: .source)
        source_path = try c.decodeIfPresent(String.self, forKey: .source_path)
        conversation_id = try c.decodeIfPresent(String.self, forKey: .conversation_id)
        approval = try c.decodeIfPresent(DeckApprovalPrompt.self, forKey: .approval)
        turns = try given ?? c.decode([DeckTranscriptTurn].self, forKey: .turns)
        viewport_tail = try c.decodeIfPresent(String.self, forKey: .viewport_tail) ?? ""
        pending_question = try c.decodeIfPresent(DeckClaudePendingQuestion.self, forKey: .pending_question)
        own_turn_over = try c.decodeIfPresent(Bool.self, forKey: .own_turn_over)
        interstitial = try c.decodeIfPresent(DeckAgentInterstitial.self, forKey: .interstitial)
        goal_state = try c.decodeIfPresent(DeckGoalState.self, forKey: .goal_state)
        earlier_offset = try c.decodeIfPresent(Int.self, forKey: .earlier_offset)
        earlier_loaded = try c.decodeIfPresent(Bool.self, forKey: .earlier_loaded)
        side_chat = try c.decodeIfPresent(DeckSideChat.self, forKey: .side_chat)
        background = try c.decodeIfPresent(DeckServedBackground.self, forKey: .background)
    }
}

public struct DeckGitFileChange: Codable, Equatable, Sendable, Identifiable {
    public var status: String
    public var path: String

    public var id: String { "\(status):\(path)" }
}

public struct DeckGitStatus: Codable, Equatable, Sendable {
    public var is_repo: Bool
    public var branch: String
    public var files: [DeckGitFileChange]
    public var diff: String
    /// `diff` is without some of the files that have one (`DeckDiffIntake`). A server does not say.
    public var diffIsCut = false

    private enum CodingKeys: String, CodingKey { case is_repo, branch, files, diff }

    public static let empty = DeckGitStatus(is_repo: false, branch: "", files: [], diff: "")
}

public struct DeckWorkspaceEntry: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var rel_path: String
    public var is_dir: Bool
    public var size: UInt64

    public var id: String { rel_path }
}

public struct DeckWorkspaceListing: Codable, Equatable, Sendable {
    public var root: String
    public var rel_path: String
    public var entries: [DeckWorkspaceEntry]

    public static let empty = DeckWorkspaceListing(root: "", rel_path: "", entries: [])
}

public struct DeckFilePreview: Codable, Equatable, Sendable {
    public var rel_path: String
    public var content: String
    public var truncated: Bool
    public var size: UInt64
}

// MARK: - Host & Agent Launch Presets

/// The thread a linked tab's terminal UI shows, and whether the agent has written it yet (it does
/// not before the first prompt).
public struct DeckLinkedTerminalThread: Equatable, Sendable {
    public var threadID: String
    public var written: Bool

    public init(threadID: String, written: Bool) {
        self.threadID = threadID
        self.written = written
    }
}

public struct DeckTerminalLink: Codable, Equatable, Sendable {
    public var socketPath: String
    public var appPID: Int32
    public var sessionID: String
    public var windowID: String
    public var blockID: String

    public init(
        socketPath: String,
        appPID: Int32,
        sessionID: String,
        windowID: String,
        blockID: String
    ) {
        self.socketPath = socketPath
        self.appPID = appPID
        self.sessionID = sessionID
        self.windowID = windowID
        self.blockID = blockID
    }
}

public struct DeckHostConfig: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var isLocal: Bool
    public var url: String
    public var token: String
    /// The user allowed this host to reach this Mac's terminals (`fugue --host mac` there):
    /// Deck registers as its peer and answers list, read and typing requests (`DeckPeerBridge`).
    public var allowPeerControl: Bool = false
    /// How the host is reached, as this Mac's server's remote host list says (`http`, `https`,
    /// `ssh`, `unixSocket`); nil for a WebSocket address (`url`).
    public var kind: String? = nil

    public static let localMac = DeckHostConfig(
        id: "local-mac",
        name: "Local Mac",
        isLocal: true,
        url: "",
        token: ""
    )
}

extension DeckHostConfig {
    private enum CodingKeys: String, CodingKey { case id, name, isLocal, url, token, allowPeerControl, kind }

    /// Hosts saved before `allowPeerControl` existed decode with it off.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isLocal = try c.decode(Bool.self, forKey: .isLocal)
        url = try c.decode(String.self, forKey: .url)
        token = try c.decode(String.self, forKey: .token)
        allowPeerControl = try c.decodeIfPresent(Bool.self, forKey: .allowPeerControl) ?? false
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
    }
}

/// The agents Deck starts. A server's `agent.catalog` (`agent_launch.v1`) says which of them a host
/// has; against an older server (or none) Deck looks for them itself.
///
/// Cursor's CLI (`cursor-agent`, or `agent`) calls itself "Grok Build" in its titles and commits.
/// Deck has one preset for it, `.cursor`, and reads "Grok Build" as its name (`infer`); a process
/// literally named `grok` is another program, for which Deck has no preset.
public enum DeckAgentPreset: String, CaseIterable, Identifiable, Sendable {
    case claude = "Claude Code"
    case codex = "Codex"
    case trae = "TRAE (traex)"
    case agy = "Antigravity (agy)"
    case cursor = "Cursor (cursor-agent)"

    public var id: String { rawValue }

    public var command: [String]? {
        switch self {
        case .claude: return ["claude"]
        case .codex: return ["codex"]
        case .trae: return ["traex"]
        case .agy: return ["agy"]
        case .cursor: return ["cursor-agent"]
        }
    }

    /// Every name the agent's CLI is installed under, the usual one first (the server's
    /// `Agent::executables`): Cursor's is `cursor-agent`, and its newer installs link `agent` too.
    public var executables: [String] {
        self == .cursor ? ["cursor-agent", "agent"] : (command ?? [])
    }

    /// The command this Mac runs the agent as: its first name `resolve` finds (Cursor falls back
    /// to `agent`), else its usual one.
    public func localCommand(resolve: (String) -> String?) -> String {
        executables.first { resolve($0) != nil } ?? command?.first ?? defaultLabel
    }

    public var defaultLabel: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .trae: return "traex"
        case .agy: return "agy"
        case .cursor: return "cursor-agent"
        }
    }

    public var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .trae: return "TRAE"
        case .agy: return "Antigravity"
        case .cursor: return "Cursor"
        }
    }

    public var subtitle: String {
        switch self {
        case .claude: return "Claude Code CLI"
        case .codex: return "Codex Coding Agent"
        case .trae: return "TRAE Coding Agent"
        case .agy: return "Deepmind Coding Agent"
        case .cursor: return "Cursor CLI Agent · Grok Build"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .claude: return "wand.and.stars"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .trae: return "bolt.fill"
        case .agy: return "sparkles"
        case .cursor: return "cursorarrow.rays"
        }
    }

    public static func infer(fromAgentName name: String) -> DeckAgentPreset? {
        let low = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.isEmpty { return nil }
        if low.contains("codex") { return .codex }
        if low.contains("trae") { return .trae }
        if low.contains("claude") { return .claude }
        if low.contains("antigravity") || low.contains("agy") { return .agy }
        // Cursor's CLI names itself "Grok Build"; a bare "grok" is another program.
        if low.contains("cursor") || low.contains("grok build") || low.contains("grok-build") { return .cursor }
        return nil
    }
}

public enum DeckClaudeModelOption: String, CaseIterable, Identifiable, Sendable {
    case `default`
    case opus
    case sonnet
    case haiku

    public var id: String { rawValue }

    public var slug: String {
        switch self {
        case .default: return ""
        case .opus: return "opus"
        case .sonnet: return "sonnet"
        case .haiku: return "haiku"
        }
    }

    public var displayName: String {
        switch self {
        case .default: return "Default"
        case .opus: return "Opus"
        case .sonnet: return "Sonnet"
        case .haiku: return "Haiku"
        }
    }

    public var subtitle: String {
        switch self {
        case .default: return "跟随 Claude CLI 默认配置"
        case .opus: return "Claude Opus"
        case .sonnet: return "Claude Sonnet"
        case .haiku: return "Claude Haiku"
        }
    }

    public static func resolve(_ raw: String?) -> DeckClaudeModelOption {
        let low = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.contains("opus") { return .opus }
        if low.contains("sonnet") { return .sonnet }
        if low.contains("haiku") { return .haiku }
        return .default
    }
}

public struct DeckAntigravityOrchestratorConfig: Equatable, Hashable, Sendable, Codable {
    public var plannerModelID: String
    public var plannerEffort: String
    public var executorModelID: String
    public var executorEffort: String

    public init(
        plannerModelID: String = "gemini-4-neon",
        plannerEffort: String = "high",
        executorModelID: String = "gemini-4-hydrogen",
        executorEffort: String = "high"
    ) {
        self.plannerModelID = plannerModelID
        self.plannerEffort = plannerEffort
        self.executorModelID = executorModelID
        self.executorEffort = executorEffort
    }

    /// Mirrors `agy v1.5.17`: when Planner and Executor use the exact same model and effort,
    /// Antigravity runs single-agent directly on that model instead of two-phase plan-and-execute.
    public var isSingleAgentEquivalent: Bool {
        !plannerModelID.isEmpty
            && plannerModelID.caseInsensitiveCompare(executorModelID) == .orderedSame
            && plannerEffort.caseInsensitiveCompare(executorEffort) == .orderedSame
    }
}

public struct DeckDraftThread: Equatable, Sendable {
    public var id: String
    public var hostID: String
    public var cwd: String
    public var agent: DeckAgentPreset
    public var modelID: String?
    public var effort: String?
    public var antigravityOrchestrator: DeckAntigravityOrchestratorConfig?
    public var accessMode: DeckAccessMode
    public var planMode: Bool
    public var existingSessionID: String?
    /// The speed picked for the new conversation (a Codex service tier, or "default"); nil when
    /// none was picked.
    public var serviceTier: String? = nil
    /// The registered command that starts the agent (`agent.commands.*`); nil: its usual one. The
    /// model is then one of the command's own, "" its default.
    public var commandID: String? = nil

    public init(
        id: String = UUID().uuidString,
        hostID: String = DeckHostConfig.localMac.id,
        cwd: String = FileManager.default.homeDirectoryForCurrentUser.path,
        agent: DeckAgentPreset = .codex,
        modelID: String? = nil,
        effort: String? = nil,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        accessMode: DeckAccessMode = .workspaceWrite,
        planMode: Bool = false,
        existingSessionID: String? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.cwd = cwd
        self.agent = agent
        self.modelID = modelID
        self.effort = effort
        self.antigravityOrchestrator = antigravityOrchestrator
        self.accessMode = accessMode
        self.planMode = planMode
        self.existingSessionID = existingSessionID
    }
}

/// The conversation an earlier agent held in a tab before the tab was handed to another agent.
/// It stays on screen above the new agent's turns, so switching agents does not lose the record.
public struct DeckCarriedSegment: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var agentName: String
    public var nextAgentName: String
    public var switchedAt: Date
    public var turns: [DeckTranscriptTurn]

    public init(
        id: String = UUID().uuidString,
        agentName: String,
        nextAgentName: String,
        switchedAt: Date = Date(),
        turns: [DeckTranscriptTurn]
    ) {
        self.id = id
        self.agentName = agentName
        self.nextAgentName = nextAgentName
        self.switchedAt = switchedAt
        self.turns = turns
    }

    /// The turns with ids that cannot collide with the live transcript shown below them.
    public var displayTurns: [DeckTranscriptTurn] {
        turns.map { turn in
            var copy = turn
            copy.id = "carried-\(id)-\(turn.id)"
            return copy
        }
    }
}

/// The thread an agent switch replaces, and the terminal tab it lives in.
public struct DeckSwitchSource: Equatable, Sendable {
    public var threadKey: String
    public var agentName: String
    public var turns: [DeckTranscriptTurn]
    public var isAppServerThread: Bool
    public var hostID: String
    public var sessionID: String?
    public var windowID: String?
    public var blockIDs: [String]
    /// What the tab is called, so the row keeps its name across the switch.
    public var title: String
}

public struct DeckPendingAgentSwitch: Equatable, Sendable {
    public let sourceThreadKey: String
    public let targetHostID: String
    public let targetAgent: DeckAgentPreset
    public var targetModelID: String?
    public var targetEffort: String?
    public var targetAntigravityOrchestrator: DeckAntigravityOrchestratorConfig?
    public var targetAccessMode: DeckAccessMode
    public var targetPlanMode: Bool
    public var carryContextSummary: Bool
    /// The speed picked for the agent taking over (a Codex service tier, or "default").
    public var targetServiceTier: String? = nil

    public init(
        sourceThreadKey: String,
        targetHostID: String,
        targetAgent: DeckAgentPreset,
        targetModelID: String? = nil,
        targetEffort: String? = nil,
        targetAntigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        targetAccessMode: DeckAccessMode = .workspaceWrite,
        targetPlanMode: Bool = false,
        carryContextSummary: Bool = true
    ) {
        self.sourceThreadKey = sourceThreadKey
        self.targetHostID = targetHostID
        self.targetAgent = targetAgent
        self.targetModelID = targetModelID
        self.targetEffort = targetEffort
        self.targetAntigravityOrchestrator = targetAntigravityOrchestrator
        self.targetAccessMode = targetAccessMode
        self.targetPlanMode = targetPlanMode
        self.carryContextSummary = carryContextSummary
    }
}

// MARK: - Composer Context Chips, Slash Commands & Thread References

public struct DeckContextChip: Identifiable, Equatable, Hashable, Sendable {
    /// A workspace path the prompt refers to (`@` list, changed files, the inspector), a file
    /// the user attached by pasting, dropping or picking it (its own absolute path on this Mac),
    /// or image data the user pasted, kept in memory (`DeckPastedImages`; `path` is its name).
    public enum Kind: Equatable, Hashable, Sendable {
        case reference
        case file
        case image
        case pastedImage
    }

    public let id: String
    public let path: String
    public let lineRange: ClosedRange<Int>?
    public let kind: Kind

    public init(path: String, lineRange: ClosedRange<Int>? = nil, kind: Kind = .reference) {
        self.path = path
        self.lineRange = lineRange
        self.kind = kind
        if let lineRange {
            self.id = "\(path):\(lineRange.lowerBound)-\(lineRange.upperBound)"
        } else {
            self.id = path
        }
    }

    public var fileName: String {
        (path as NSString).lastPathComponent
    }

    public var isAttachment: Bool { kind != .reference }

    public var displayLabel: String {
        if isAttachment { return path.hasSuffix("/") ? "\(fileName)/" : fileName }
        if let lineRange {
            if lineRange.lowerBound == lineRange.upperBound {
                return "@\(fileName):L\(lineRange.lowerBound)"
            }
            return "@\(fileName):L\(lineRange.lowerBound)-L\(lineRange.upperBound)"
        }
        return path.hasSuffix("/") ? "@\(fileName)/" : "@\(fileName)"
    }

    public var promptReference: String {
        // A pasted image is not named in the text: it is pasted into the agent's input, or
        // given as a file once the route is known (`DeckImagePaste`).
        if kind == .pastedImage { return "" }
        // Attached files have absolute paths, often with spaces (screenshots): quoted, as
        // Claude Code reads `@"…"`.
        if isAttachment {
            return path.contains(where: { $0.isWhitespace || $0 == "\"" }) ? "@\"\(path)\"" : "@\(path)"
        }
        if let lineRange {
            if lineRange.lowerBound == lineRange.upperBound {
                return "@\(path):L\(lineRange.lowerBound)"
            }
            return "@\(path):L\(lineRange.lowerBound)-L\(lineRange.upperBound)"
        }
        return "@\(path)"
    }
}

/// A passage of the conversation the next prompt is about (the 引用 button): shown as a card
/// above the input and sent as a Markdown quote ahead of the prompt, headed by who wrote it and,
/// when the receiving agent did not hold that conversation, where it comes from.
public struct DeckQuote: Identifiable, Equatable, Sendable {
    /// Longer passages are cut here: the agent still has the whole message in its context.
    public static let maxCharacters = 4000

    public let id: String
    public let text: String
    /// Who wrote it: the agent's name, or 你.
    public let author: String
    /// Part of a message (what was selected) rather than all of it.
    public let isExcerpt: Bool
    /// The conversation it was quoted from.
    public let source: DeckQuoteSource

    public init(text: String, author: String, isExcerpt: Bool, source: DeckQuoteSource = DeckQuoteSource()) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = trimmed.count > Self.maxCharacters
            ? String(trimmed.prefix(Self.maxCharacters)) + "\n…"
            : trimmed
        self.author = author
        self.isExcerpt = isExcerpt
        self.source = source
        self.id = UUID().uuidString
    }

    /// The user's own words (the author is 你).
    public var isFromUser: Bool { author == "你" }

    /// The first lines with text in them, for the card.
    public var previewLines: [String] {
        Array(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(2))
    }
}

/// Where a quoted passage comes from: the thread it was quoted in and the agent that held the
/// conversation. A passage from before an agent switch, or from another thread, is not in the
/// receiving agent's own context, and the quote says so.
public struct DeckQuoteSource: Equatable, Sendable {
    /// The thread (sidebar row) it was quoted in; nil when not known.
    public var threadKey: String?
    public var threadTitle: String
    /// The agent that held the conversation the passage is from.
    public var agentName: String
    /// From the record an earlier agent left in the thread before an agent switch.
    public var isEarlierAgent: Bool

    public init(threadKey: String? = nil, threadTitle: String = "", agentName: String = "", isEarlierAgent: Bool = false) {
        self.threadKey = threadKey
        self.threadTitle = threadTitle
        self.agentName = agentName
        self.isEarlierAgent = isEarlierAgent
    }
}

/// Where a prompt with quotes goes.
public struct DeckQuoteDestination: Equatable, Sendable {
    /// The thread it is sent in; nil for a thread the prompt creates.
    public var threadKey: String?
    public var agentName: String
    /// The thread an agent switch replaces: what was said there was said to the previous agent.
    public var switchedFromThreadKey: String?

    public init(threadKey: String?, agentName: String, switchedFromThreadKey: String? = nil) {
        self.threadKey = threadKey
        self.agentName = agentName
        self.switchedFromThreadKey = switchedFromThreadKey
    }
}

/// Where a quote comes from, seen from where it is sent.
public enum DeckQuoteOrigin: Equatable, Sendable {
    /// The receiving agent's own conversation.
    case sameConversation
    /// The conversation an earlier agent held in the thread, before the agent was switched.
    case earlierAgent(String)
    /// Another thread.
    case otherThread(title: String, agentName: String)

    public static func of(_ quote: DeckQuote, sentTo destination: DeckQuoteDestination?) -> DeckQuoteOrigin {
        let source = quote.source
        if source.isEarlierAgent { return .earlierAgent(source.agentName) }
        guard let destination, let sourceKey = source.threadKey else { return .sameConversation }
        if sourceKey == destination.switchedFromThreadKey { return .earlierAgent(source.agentName) }
        if sourceKey != destination.threadKey {
            return .otherThread(title: source.threadTitle, agentName: source.agentName)
        }
        return .sameConversation
    }
}

/// The line that heads a quote: who wrote it and, when the receiving agent did not hold that
/// conversation, where it comes from. English whatever the UI language (user decision
/// 2026-12-19), the Web Shell page's too (palette.js `composed`):
///
///     Quoting <agent>'s reply:                 Quoting my earlier message:
///     Quoting part of <agent>'s reply:         Quoting part of my earlier message:
///     … (from this conversation with <agent>, before the agent was switched):
///     … (from another conversation “<title>” with <agent>):    title and agent each when known
///
/// `DeckSentPrompt.parse` reads these back, and the Chinese ones Deck wrote before
/// ("引用 <agent> 的回复：", "引用我之前的消息中的一段（出自…）：").
public func deckQuoteHeading(_ quote: DeckQuote, destination: DeckQuoteDestination?) -> String {
    let part = quote.isExcerpt ? "part of " : ""
    let whose = quote.isFromUser ? "Quoting \(part)my earlier message" : "Quoting \(part)\(quote.author)'s reply"
    switch DeckQuoteOrigin.of(quote, sentTo: destination) {
    case .sameConversation:
        return "\(whose):"
    case .earlierAgent(let agent):
        let who = agent.isEmpty ? DeckSentPrompt.previousAgent : agent
        return "\(whose) (from this conversation with \(who), before the agent was switched):"
    case .otherThread(let title, let agent):
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let which = cleanTitle.isEmpty ? "another conversation" : "another conversation “\(cleanTitle)”"
        let with = agent.isEmpty ? "" : " with \(agent)"
        return "\(whose) (from \(which)\(with)):"
    }
}

/// The prompt with its quotes ahead of it, each a Markdown block quote headed by who wrote it and
/// where it comes from (`deckQuoteHeading`).
public func formatDeckPromptWithQuotes(text: String, quotes: [DeckQuote], destination: DeckQuoteDestination? = nil) -> String {
    let blocks = quotes.filter { !$0.text.isEmpty }.map { quote in
        ([deckQuoteHeading(quote, destination: destination)] + quote.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
    }
    guard !blocks.isEmpty else { return text }
    let quoted = blocks.joined(separator: "\n\n")
    return text.isEmpty ? quoted : "\(quoted)\n\n\(text)"
}

public func formatDeckPromptWithChips(text: String, chips: [DeckContextChip]) -> String {
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !chips.isEmpty else { return trimmedText }
    let existingTokens = Set(trimmedText.split(whereSeparator: \.isWhitespace).map(String.init))
    let missingRefs = chips.map(\.promptReference).filter { !$0.isEmpty && !existingTokens.contains($0) && !trimmedText.contains($0) }
    guard !missingRefs.isEmpty else { return trimmedText }
    let prefix = missingRefs.joined(separator: " ")
    if trimmedText.isEmpty {
        return prefix
    }
    return "\(prefix)\n\(trimmedText)"
}

public struct DeckNormalizedURL: Equatable, Sendable {
    public var baseURL: String
    public var token: String
}

public func normalizeDeckServerURL(_ rawURL: String, manualToken: String) -> DeckNormalizedURL? {
    var trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if !trimmed.lowercased().hasPrefix("http://")
        && !trimmed.lowercased().hasPrefix("https://")
        && !trimmed.lowercased().hasPrefix("ws://")
        && !trimmed.lowercased().hasPrefix("wss://")
    {
        trimmed = "http://" + trimmed
    }
    if trimmed.lowercased().hasPrefix("ws://") {
        trimmed = "http://" + trimmed.dropFirst(5)
    } else if trimmed.lowercased().hasPrefix("wss://") {
        trimmed = "https://" + trimmed.dropFirst(6)
    }
    guard let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
        return nil
    }
    let scheme = comps.scheme ?? "http"
    let port = comps.port.map { ":\($0)" } ?? ""
    let relayPathPrefix: String = {
        let segs = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let tIdx = segs.firstIndex(of: "t"), tIdx + 1 < segs.count else { return "" }
        let tid = segs[tIdx + 1]
        guard tid.count >= 8, tid.count <= 64 else { return "" }
        return "/" + segs[0...(tIdx + 1)].joined(separator: "/")
    }()
    let extractedToken = comps.queryItems?.first(where: { $0.name == "token" })?.value ?? ""
    let finalToken = manualToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? extractedToken
        : manualToken.trimmingCharacters(in: .whitespacesAndNewlines)
    return DeckNormalizedURL(baseURL: "\(scheme)://\(host)\(port)\(relayPathPrefix)", token: finalToken)
}

// MARK: - Terminal-Parity ADE Session Naming & Pending New Tabs

/// Exact word lists & collision-avoidance algorithm matching Fugue Terminal's `WorkspaceSlug`.
public enum DeckWorkspaceSlug {
    public static let adjectives: [String] = [
        "amber", "arid", "bold", "brave", "calm", "cosmic", "crisp", "dawn", "drifting",
        "dusty", "eager", "electric", "fading", "floral", "gentle", "hidden", "humming", "icy",
        "lively", "lunar", "misty", "morning", "polished", "quiet", "restless", "rolling", "shy",
        "silent", "solar", "sparkling", "still", "sunlit", "tidal", "twilight", "wandering", "wispy"
    ]

    public static let nouns: [String] = [
        "atoll", "basin", "bay", "brook", "canyon", "cedar", "cliff", "cove", "dune", "ember",
        "fjord", "forest", "glade", "harbour", "hollow", "lagoon", "meadow", "mesa", "moor", "orchard",
        "pine", "prairie", "reef", "ridge", "river", "shoal", "sierra", "spire", "steppe", "summit",
        "thicket", "tundra", "valley", "willow", "alcove", "bluff", "creek", "delta", "grotto", "isle",
        "marsh", "narrows", "oasis", "quarry", "savanna", "strait", "terrace", "vale"
    ]

    private static let adjectiveSet = Set(adjectives)
    private static let nounSet = Set(nouns)

    public static func nextDefault(avoiding existing: Set<String> = []) -> String {
        let lowerExisting = Set(existing.map { $0.lowercased() })
        for _ in 0..<64 {
            let candidate = "\(adjectives.randomElement() ?? "calm")-\(nouns.randomElement() ?? "harbour")"
            if !lowerExisting.contains(candidate) {
                return candidate
            }
        }
        for adjective in adjectives.shuffled() {
            for noun in nouns.shuffled() {
                let candidate = "\(adjective)-\(noun)"
                if !lowerExisting.contains(candidate) {
                    return candidate
                }
            }
        }
        var suffix = 2
        let base = "\(adjectives[0])-\(nouns[0])"
        while lowerExisting.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    public static func isValidDefault(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return adjectiveSet.contains(String(parts[0])) && nounSet.contains(String(parts[1]))
    }
}

/// A window Deck started an agent in, listed as that agent until Fugue sees the agent run.
public struct DeckLaunchedAgentWindow: Equatable, Sendable {
    public var agentName: String
    public var since: Date
    /// When Fugue first reported the agent running in the window. The mark stays a few seconds
    /// more (`settling`): while an agent starts, Fugue can report its shell in front once more
    /// (the launch command's wrapper, a process lookup that came back late), and the window,
    /// selected, then left the list for that update and the selection fell back to the first
    /// session's tab (QA 2026-12-07: the centre flashed another tab).
    public var runningSince: Date? = nil

    public static let settling: TimeInterval = 8

    public init(agentName: String, since: Date = Date()) {
        self.agentName = agentName
        self.since = since
    }
}

/// A conversation Deck just started in a new tab's window. Until the agent has logged it, what
/// a reader finds for the window is another conversation of the folder: Claude Code registers
/// its new session a moment after it starts, and before that this Mac's reader falls back to
/// the folder's latest log; a host's fugue-server always reads the folder's newest log, which
/// stays the previous conversation until the first prompt is written (QA 2026-12-07: a new
/// DevBox tab showed an older "hi / test msg" conversation for half a second).
public struct DeckFreshConversation: Equatable, Sendable {
    public var since: Date
    /// The prompt Deck started it with; the conversation is the agent's own once a log has it.
    public var firstPrompt: String?
    /// Logs read for the window that are not this conversation's.
    public var foreignPaths: Set<String> = []

    /// How long a new conversation is watched for: a prompt that never arrives (a trust screen
    /// declined, the agent quit) does not hide the tab's conversation for good.
    public static let watchFor: TimeInterval = 120

    public init(since: Date = Date(), firstPrompt: String?) {
        self.since = since
        let trimmed = firstPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.firstPrompt = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    /// `read` as the new conversation shows it: without the turns of another conversation.
    /// `fresh` is nil once the read is the agent's own conversation, which is then shown as read.
    public static func screened(_ read: DeckStructuredTranscript, fresh: inout DeckFreshConversation?, now: Date = Date()) -> DeckStructuredTranscript {
        guard var watch = fresh else { return read }
        guard now.timeIntervalSince(watch.since) < watchFor else {
            fresh = nil
            return read
        }
        let path = read.source_path ?? ""
        if read.turns.isEmpty {
            // A log named and empty: the reader found the new conversation's own.
            if !path.isEmpty, read.source.hasPrefix("track_a") { fresh = nil }
            return read
        }
        if let prompt = watch.firstPrompt {
            if read.turns.contains(where: { $0.kind == .user && Self.sameMessage($0.text, prompt) }) {
                fresh = nil
                return read
            }
        } else if !watch.foreignPaths.contains(path), !watch.foreignPaths.isEmpty || path.isEmpty {
            // Started without a prompt: the first log read with turns in it was there before;
            // another one after it is the new conversation, written as the user types.
            fresh = nil
            return read
        }
        if !path.isEmpty { watch.foreignPaths.insert(path) }
        fresh = watch
        var empty = read
        empty.turns = []
        empty.source_path = ""
        empty.pending_question = nil
        empty.own_turn_over = nil
        return empty
    }

    /// A logged user message against the prompt typed: the same words, however wrapped; the log
    /// may cut a long one or add to it (pasted images).
    static func sameMessage(_ logged: String, _ prompt: String) -> Bool {
        func squeeze(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let a = squeeze(logged), b = squeeze(prompt)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let head = String(b.prefix(60))
        return a == b || a.hasPrefix(head) || (a.count >= 20 && b.hasPrefix(String(a.prefix(60))))
    }
}

/// Newly created ADE Session container before its first Agent Tab is materialized in Fugue Terminal / Server.
public struct DeckPendingSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostID: String
    public var label: String
    public var cwd: String
    public let createdAt: Date
    /// The session Fugue made for it, once asked: the pending session gives way to it (its tabs
    /// move there) as soon as Fugue lists it, in the update that lists it.
    public var realSessionID: String? = nil

    public init(
        id: String = "ade-session:\(UUID().uuidString)",
        hostID: String,
        label: String,
        cwd: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.label = label
        self.cwd = cwd
        self.createdAt = createdAt
    }
}

/// Newly created ADE Tab that opens an interactive Agent Picker instead of spawning a blank terminal shell.
public struct DeckPendingTab: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostID: String
    public var sessionID: String
    public var title: String
    public var cwd: String
    public var selectedAgent: DeckAgentPreset
    public var selectedModelID: String?
    public var selectedEffort: String?
    public var antigravityOrchestrator: DeckAntigravityOrchestratorConfig?
    public var accessMode: DeckAccessMode
    public var planMode: Bool
    /// The speed picked for the tab's agent (a Codex service tier, or "default").
    public var serviceTier: String? = nil
    public let createdAt: Date
    /// The registered command picked for it, as `DeckDraftThread.commandID`.
    public var commandID: String? = nil
    /// The Fugue window the tab's agent was started in: the tab stays, launching and selected,
    /// until Fugue lists that window, then gives way to it in that same update.
    public var materializingWindowID: String? = nil
    /// The App-Server thread (its key) the tab's agent was started as: the tab gives way to it
    /// once the thread's terminal tab is linked, so the thread's row shows up where it stays.
    public var materializingAppThreadKey: String? = nil
    /// The prompt the tab's agent is being started with (sent from the new-agent page).
    public var firstPrompt: String? = nil

    public init(
        id: String = "ade-tab:\(UUID().uuidString)",
        hostID: String,
        sessionID: String,
        title: String = "新建 Agent",
        cwd: String,
        selectedAgent: DeckAgentPreset = .claude,
        selectedModelID: String? = nil,
        selectedEffort: String? = nil,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        accessMode: DeckAccessMode = .workspaceWrite,
        planMode: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.sessionID = sessionID
        self.title = title
        self.cwd = cwd
        self.selectedAgent = selectedAgent
        self.selectedModelID = selectedModelID
        self.selectedEffort = selectedEffort
        self.antigravityOrchestrator = antigravityOrchestrator
        self.accessMode = accessMode
        self.planMode = planMode
        self.createdAt = createdAt
    }
}

// MARK: - Per-Thread Conversation Scroll Memory

/// Fingerprint of visible conversation content used to detect whether new messages,
/// thinking steps, or tool calls arrived while the user was viewing another tab.
public struct DeckTranscriptContentSignature: Equatable, Hashable, Sendable {
    public let turnCount: Int
    public let lastTurnID: String
    public let lastTurnTextLength: Int
    public let lastTurnThinkingLength: Int
    public let lastTurnStepsCount: Int
    public let lastTurnToolsCount: Int
    public let lastTurnTailStepLength: Int
    public let emptyViewportTailHash: Int

    public static let empty = DeckTranscriptContentSignature(
        turnCount: 0,
        lastTurnID: "",
        lastTurnTextLength: 0,
        lastTurnThinkingLength: 0,
        lastTurnStepsCount: 0,
        lastTurnToolsCount: 0,
        lastTurnTailStepLength: 0,
        emptyViewportTailHash: 0
    )

    public init(
        turnCount: Int,
        lastTurnID: String,
        lastTurnTextLength: Int,
        lastTurnThinkingLength: Int,
        lastTurnStepsCount: Int,
        lastTurnToolsCount: Int,
        lastTurnTailStepLength: Int,
        emptyViewportTailHash: Int
    ) {
        self.turnCount = turnCount
        self.lastTurnID = lastTurnID
        self.lastTurnTextLength = lastTurnTextLength
        self.lastTurnThinkingLength = lastTurnThinkingLength
        self.lastTurnStepsCount = lastTurnStepsCount
        self.lastTurnToolsCount = lastTurnToolsCount
        self.lastTurnTailStepLength = lastTurnTailStepLength
        self.emptyViewportTailHash = emptyViewportTailHash
    }

    public init(transcript: DeckStructuredTranscript?) {
        guard let transcript else {
            self = .empty
            return
        }
        let last = transcript.turns.last
        let resolved = last?.resolvedSteps ?? []
        // UTF-8 byte counts are O(1) on native strings; this runs on every body evaluation.
        var tailLen = 0
        if let tail = resolved.last {
            tailLen += tail.text?.utf8.count ?? 0
            if let tool = tail.tool {
                tailLen += tool.name.utf8.count
                tailLen += tool.detail.utf8.count
                tailLen += tool.output?.utf8.count ?? 0
            }
        }
        self.turnCount = transcript.turns.count
        self.lastTurnID = last?.id ?? ""
        self.lastTurnTextLength = last?.text.utf8.count ?? 0
        self.lastTurnThinkingLength = last?.thinking?.utf8.count ?? 0
        self.lastTurnStepsCount = resolved.count
        self.lastTurnToolsCount = last?.tools.count ?? 0
        self.lastTurnTailStepLength = tailLen
        self.emptyViewportTailHash = transcript.turns.isEmpty ? transcript.viewport_tail.hashValue : 0
    }
}

public struct DeckThreadScrollBookmark: Equatable, Sendable {
    public var isPinnedToBottom: Bool
    /// Distance from the top of the document. Only a rough fallback: the conversation is a lazy
    /// stack whose unrealized rows have estimated heights, so the same offset can land elsewhere.
    public var offsetY: CGFloat
    /// The turn at the top of the viewport, the reliable way back to the same content.
    public var anchorTurnID: String?
    /// How far the viewport top sits below the top edge of `anchorTurnID` (negative when above it).
    public var anchorOffset: CGFloat
    public var contentSignature: DeckTranscriptContentSignature

    public init(
        isPinnedToBottom: Bool,
        offsetY: CGFloat,
        anchorTurnID: String? = nil,
        anchorOffset: CGFloat = 0,
        contentSignature: DeckTranscriptContentSignature
    ) {
        self.isPinnedToBottom = isPinnedToBottom
        self.offsetY = max(0, offsetY)
        self.anchorTurnID = anchorTurnID
        self.anchorOffset = anchorOffset
        self.contentSignature = contentSignature
    }
}

public enum DeckTabScrollAction: Equatable, Sendable {
    case scrollToBottom
    case restoreOffset(CGFloat)
    case restoreAnchor(turnID: String, offset: CGFloat, fallbackOffsetY: CGFloat)
}
