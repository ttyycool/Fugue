import Darwin
import Foundation

public struct DeckAgentSessionHint: Equatable, Sendable {
    public var agent: String
    public var sessionID: String
    public var dataDir: String

    public init(agent: String, sessionID: String, dataDir: String) {
        self.agent = agent
        self.sessionID = sessionID
        self.dataDir = dataDir
    }
}

/// Client-side Track A reader for local macOS Coding Agent panes owned by Fugue GUI (`LocalControlSocket`).
/// Inspects descendant process open files via Darwin `libproc` and reads native Claude Code, Antigravity (`agy`),
/// and Codex/TRAE transcripts directly from disk, falling back cleanly to Track B terminal capture.
public enum DeckLocalTrackAReader {
    private static let tailByteLimit = 4 * 1024 * 1024
    static let maxReturnedTurns = 80
    /// What a quick read takes of a log's end (`readingQuickly`): its last few turns.
    static let quickTailByteLimit = 256 * 1024

    /// Set while reading only the end of the logs (`readingQuickly`).
    @TaskLocal static var quickTailBytes: Int?

    /// `body` with the logs read only as far back as `quickTailByteLimit`: a conversation to show
    /// at once, its earlier turns read afterwards by the usual read. In milliseconds where the
    /// usual read takes tens to hundreds (4 MB of JSON lines). Not cached: the usual read follows.
    public static func readingQuickly<T>(_ body: () throws -> T) rethrows -> T {
        try $quickTailBytes.withValue(quickTailByteLimit, operation: body)
    }

    // MARK: - Unified Track A + Track B Entrypoint

    /// `processEnvironment` reads a process's own environment (Claude Code's `CLAUDE_CONFIG_DIR`
    /// says where its sessions are); tests give their own.
    public static func extractTranscript(
        block: DeckBlockSnapshot,
        capturedPlain: String,
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        processEnvironment: (Int32) -> [String: String]? = DeckLocalTrackAReader.processEnvironment(pid:)
    ) -> (transcript: DeckStructuredTranscript, discoveredAppServerThreadID: String?) {
        let plain = DeckTranscriptFallback.stripANSI(capturedPlain)
        let approval = DeckTranscriptFallback.detectApproval(plain)
        let agentName = block.agentName

        let hint = locateAgentSessionHint(block: block)
        let discoveredThreadID: String? = {
            guard let hint, (hint.agent == "codex" || hint.agent == "traex"), !hint.sessionID.isEmpty else {
                return nil
            }
            return hint.sessionID
        }()

        var activity = inferActivity(block: block, plain: plain, hasApproval: approval != nil)

        if let extracted = tryExtractStructuredTurns(block: block, hint: hint, homeDir: homeDir, screen: plain,
                                                     isWorking: activity == .working, processEnvironment: processEnvironment) {
            if activity == .idle && approval != nil {
                activity = .waiting_for_user
            }
            var turns = extracted.turns
            if extracted.source == "track_a_antigravity", activity != .working,
               appendScreenError(from: plain, to: &turns) {
                activity = .error
            }
            activity = settledActivity(activity, turns: turns)
            // Claude Code waiting on its own question (AskUserQuestion) is waiting for the user.
            let liveClaudeLog = extracted.source == "track_a_claude" && block.exited == nil && !extracted.path.isEmpty
            let needsBackgroundCheck = liveClaudeLog && (block.backgroundWork?.agentCount ?? 0 > 0)
            let claudeTailMeta = liveClaudeLog
                ? cachedClaudeTailMeta(at: URL(fileURLWithPath: extracted.path), needsTailLines: needsBackgroundCheck)
                : nil
            var question = claudeTailMeta?.question
            // Cursor CLI waiting on AskQuestion (from store.db or its live Ink picker on screen).
            if question == nil && extracted.source == "track_a_cursor" && block.exited == nil {
                let storeURL = extracted.path.isEmpty ? nil : URL(fileURLWithPath: extracted.path)
                question = DeckCursorQuestion.pendingQuestion(inStore: storeURL, screen: plain)
            }
            // Antigravity (`agy`) waiting on `ask_question` in its transcript or live terminal screen.
            if question == nil && extracted.source == "track_a_antigravity" && block.exited == nil {
                let logURL = extracted.path.isEmpty ? nil : URL(fileURLWithPath: extracted.path)
                question = DeckAntigravityQuestion.pendingQuestion(inLog: logURL, screen: plain)
            }
            // Codex / TRAE in a terminal tab waiting on `request_user_input`, else on an async
            // question nobody answered (`request_user_input_async`, DeckCodexAsyncQuestion).
            if question == nil && extracted.source == "track_a_codex" && block.exited == nil {
                let rolloutURL = extracted.path.isEmpty ? nil : URL(fileURLWithPath: extracted.path)
                let kind = (agentName == "TRAE" || block.program_name.lowercased().contains("trae")) ? "traex" : "codex"
                question = DeckCodexTerminalQuestion.pendingQuestion(inRollout: rolloutURL, screen: plain, pickerKind: kind)
                if question == nil, let rolloutURL {
                    question = DeckCodexAsyncQuestion.pendingQuestion(inRolloutFile: rolloutURL, agent: kind)
                }
            }
            // An async question holds nothing up: a Codex that works on is working.
            if let question, !(question.isAsyncQuestion && activity == .working) { activity = .waiting_for_user }
            var transcript = DeckStructuredTranscript(
                agent_name: agentName,
                activity: activity,
                source: extracted.source,
                source_path: extracted.path,
                approval: question != nil ? nil : approval,
                turns: turns,
                viewport_tail: plain
            )
            transcript.pending_question = question
            if extracted.source == "track_a_cursor" {
                let logged = extracted.path.isEmpty
                    ? DeckGoalParser.goal(inCursorMessages: [])
                    : cursorStoreRead(at: URL(fileURLWithPath: extracted.path)).facts.goal
                transcript.goal_state = DeckGoalParser.merged(logged, screen: plain)
            } else if extracted.source == "track_a_claude" {
                // The goal's text, and whether it was met, from the log; the screen line still
                // decides whether a goal shows and whether it is active or paused.
                transcript.goal_state = DeckGoalParser.claudeGoal(logPath: extracted.path, screen: plain)
            } else if extracted.source == "track_a_codex" {
                // Codex and TRAE name the objective in each `thread_goal_updated` rollout event.
                transcript.goal_state = DeckGoalParser.codexGoal(rolloutPath: extracted.path, screen: plain)
            } else {
                // Other agents log no goal text Deck reads: the screen line alone (a completed one
                // alone shows nothing, having no text).
                transcript.goal_state = DeckGoalParser.merged(nil, screen: plain, unknownObjective: "")
            }
            transcript.earlier_offset = extracted.earlier
            transcript.side_chat = extracted.sideChat
            // Subagents running: is Claude Code's own turn over (waiting for them) or going on?
            if needsBackgroundCheck, let logTail = claudeTailMeta?.tailLines {
                transcript.own_turn_over = DeckBackgroundWork.claudeOwnTurnOver(logLines: logTail, screen: plain)
            }
            return (transcript, discoveredThreadID)
        }

        var fallback = DeckTranscriptFallback.buildTranscript(block: block, rawTerminalOutput: capturedPlain)
        if block.exited == nil {
            let screenQ = DeckCursorQuestion.pendingQuestion(inStore: nil, screen: plain)
                ?? DeckCodexTerminalQuestion.pendingQuestion(
                    inRollout: nil,
                    screen: plain,
                    pickerKind: (agentName == "TRAE" || block.program_name.lowercased().contains("trae")) ? "traex" : "codex"
                )
                ?? DeckAntigravityQuestion.pendingQuestion(inLog: nil, screen: plain)
            if let screenQ {
                fallback.pending_question = screenQ
                fallback.approval = nil
                fallback.activity = .waiting_for_user
            }
        }
        return (fallback, discoveredThreadID)
    }

    /// The last thing the agent logged is an error (usage limit, a failed request): the
    /// conversation stopped on it, it is not simply idle or done.
    static func settledActivity(_ activity: DeckActivityState, turns: [DeckTranscriptTurn]) -> DeckActivityState {
        guard activity == .idle || activity == .done, turns.last?.kind == .system else { return activity }
        return .error
    }

    /// An error the agent printed but did not log (agy failing before it starts a turn) goes
    /// at the end of the conversation, after the prompt it answers. The prompt is added too
    /// when the log does not have it, which is the case when the turn never started.
    /// Returns true when an error was added.
    static func appendScreenError(from plain: String, to turns: inout [DeckTranscriptTurn]) -> Bool {
        guard let found = DeckTranscriptFallback.detectPromptError(plain) else { return false }
        // The log already ends with the error.
        if turns.last?.kind == .system { return false }
        // Ids from the text, so the same error keeps its row from one refresh to the next.
        let key = "\(found.prompt)|\(found.message)"
        let promptLogged = turns.last.map { $0.kind == .user && normalizedPrompt($0.text) == normalizedPrompt(found.prompt) } ?? false
        if !promptLogged {
            turns.append(DeckTranscriptTurn(id: "screen-prompt:\(key)", kind: .user, text: found.prompt))
        }
        turns.append(DeckTranscriptTurn(id: "screen-error:\(key)", kind: .system, text: found.message))
        return true
    }

    /// A prompt as the agent echoes it: wrapped, and without the trailing spaces.
    private static func normalizedPrompt(_ text: String) -> String {
        text.split(whereSeparator: { $0 == "\n" || $0 == " " }).joined(separator: " ")
    }

    private static func inferActivity(
        block: DeckBlockSnapshot,
        plain: String,
        hasApproval: Bool
    ) -> DeckActivityState {
        if let reported = block.statusActivity, reported != .idle { return reported }
        if hasApproval { return .waiting_for_user }
        if block.statusActivity == .idle { return .idle }
        if let code = block.exited { return DeckBlockSnapshot.exitedWithError(code) ? .error : .done }
        let tail = plain.split(separator: "\n").suffix(6).joined(separator: "\n").lowercased()
        if tail.contains("esc to interrupt") || tail.contains("thinking") || tail.contains("working") {
            return .working
        }
        return .idle
    }

    private static func tryExtractStructuredTurns(
        block: DeckBlockSnapshot,
        hint: DeckAgentSessionHint?,
        homeDir: String,
        screen: String = "",
        isWorking: Bool = false,
        processEnvironment: (Int32) -> [String: String]? = DeckLocalTrackAReader.processEnvironment(pid:)
    ) -> (source: String, path: String, turns: [DeckTranscriptTurn], earlier: Int?, sideChat: DeckSideChat?)? {
        if let hint {
            if hint.agent == "agy" {
                let logsDir = URL(fileURLWithPath: hint.dataDir)
                    .appendingPathComponent("brain", isDirectory: true)
                    .appendingPathComponent(hint.sessionID, isDirectory: true)
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                // The full log, else the compact one (`antigravityLogURL`). The path is the
                // transcript's `source_path`: its turns' ids and offsets are that file's, and what
                // keeps them goes by it (`DeckStore.keepingEarlierTurns`, `earlierTurns`).
                let preferredURL = antigravityLogURL(logsDir.appendingPathComponent(antigravityFullLogName))
                // The agent's own log, found: no turns in it yet is a conversation that has not
                // started (a new session, `/clear`), not a reason to show the terminal screen.
                if FileManager.default.fileExists(atPath: preferredURL.path) {
                    let log = parseAntigravityLog(at: preferredURL)
                    return ("track_a_antigravity", preferredURL.path, log?.turns ?? [], log?.earlierOffset, nil)
                }
                // The session agy holds has no log until its first prompt (right after `/clear`):
                // empty, not the terminal screen, and not the cleared session agy still holds open.
                return ("track_a_antigravity", "", [], nil, nil)
            }
            if hint.agent == "codex" || hint.agent == "traex" {
                let sessionsDir = URL(fileURLWithPath: hint.dataDir).appendingPathComponent("sessions", isDirectory: true)
                if let jsonl = findFileContaining(in: sessionsDir, needle: hint.sessionID, suffix: ".jsonl") {
                    let log = parseCodexLog(at: jsonl)
                    return ("track_a_codex", jsonl.path, log?.turns ?? [], log?.earlierOffset, nil)
                }
            }
        }

        let lowerProg = block.program_name.lowercased()
        let agentName = block.agentName
        // Codex / TRAE that keep no session file open (Codex 0.174, a TUI on an app-server).
        if agentName == "Codex" || agentName == "TRAE" || lowerProg.contains("codex") || lowerProg.contains("trae") {
            let agent = (agentName == "TRAE" || lowerProg.contains("trae")) ? "traex" : "codex"
            switch codexConversation(block: block, agent: agent, homeDir: homeDir) {
            case .rollout(let rollout):
                let log = parseCodexLog(at: rollout)
                return ("track_a_codex", rollout.path, log?.turns ?? [], log?.earlierOffset, nil)
            case .notWritten:
                return ("track_a_codex", "", [], nil, nil)
            case .unknown:
                break
            }
            // Codex is running but has written no conversation of its own: a new one, which Codex
            // does not record until the first prompt (its title is the thread id, or "Codex" once
            // Fugue drops the id). It is empty; the screen (banner, input box) is not a conversation.
            if codexThreadIDPrefix(inTitle: block.title) != nil || !codexProcessIDs(block: block).isEmpty {
                return ("track_a_codex", "", [], nil, nil)
            }
        }
        // Cursor's agent keeps its chat in SQLite; found, it is the conversation, even when it
        // has no turns yet. Prompts typed and queued in the terminal follow it.
        if agentName == "Cursor" {
            func typed(chat: URL?, after turns: [DeckTranscriptTurn]) -> [DeckTranscriptTurn] {
                guard block.exited == nil else { return [] }
                let started = cursorProcesses(block: block).agents.compactMap(processStartTime(pid:)).min()
                let effectiveChat = chat ?? URL(fileURLWithPath: "/nonexistent")
                return cursorTypedPrompts(
                    chat: effectiveChat,
                    turns: turns,
                    agentStarted: started?.addingTimeInterval(-2) ?? .distantFuture,
                    screen: screen,
                    isWorking: isWorking
                )
            }
            switch cursorChat(block: block, homeDir: homeDir) {
            case .store(let store):
                let log = parseCursorLog(at: store)
                let turns = log?.turns ?? []
                return ("track_a_cursor", store.path, turns + typed(chat: store.deletingLastPathComponent(), after: turns), log?.earlierOffset, nil)
            case .notWritten(let chat):
                return ("track_a_cursor", "", typed(chat: chat, after: []), nil, nil)
            case .unknown:
                break
            }
        }
        // agy running with no session open yet (just started): an empty conversation. Its banner
        // and input box are not one.
        if hint == nil, block.exited == nil, !agyProcessIDs(block: block).isEmpty {
            return ("track_a_antigravity", "", [], nil, nil)
        }
        if lowerProg.contains("claude") || agentName == "Claude Code" {
            var candidatePIDs: [Int32] = []
            if block.foreground_group > 0 { candidatePIDs.append(block.foreground_group) }
            if block.pid > 0 {
                if !candidatePIDs.contains(block.pid) { candidatePIDs.append(block.pid) }
                for child in descendantPIDs(of: block.pid) where !candidatePIDs.contains(child) {
                    candidatePIDs.append(child)
                }
            }
            // The session Claude Code registered for the process names its log. `/clear` and
            // `/resume` change it. Right after a start or a `/clear` the log has no conversation
            // yet, or is not written yet: that is an empty conversation. Falling through showed
            // the terminal screen as a conversation, or the project's latest log, which is
            // another session's (the one just cleared, or another tab's).
            // Each process's own config folder (`CLAUDE_CONFIG_DIR`) holds its registration. The
            // project's newest log stands in only for a Claude Code that keeps no registry at all.
            if let session = claudeRegisteredSession(pids: candidatePIDs, homeDir: homeDir, processEnvironment: processEnvironment) {
                let log = session.exists ? parseClaudeLog(at: session.url) : nil
                return ("track_a_claude", session.url.path, log?.turns ?? [], log?.earlierOffset, log?.sideChat)
            }
            if !block.cwd.isEmpty,
               let configDir = claudeConfigDirectoryWithoutRegistry(pids: candidatePIDs, homeDir: homeDir, processEnvironment: processEnvironment),
               let url = findClaudeJSONL(cwd: block.cwd, title: block.title, configDir: configDir),
               let log = parseClaudeLog(at: url) {
                return ("track_a_claude", url.path, log.turns, log.earlierOffset, log.sideChat)
            }
        }

        return nil
    }

    // MARK: - Process Tree & Open File Discovery

    public static func locateAgentSessionHint(block: DeckBlockSnapshot) -> DeckAgentSessionHint? {
        guard block.pid > 0 else { return nil }
        let hintTarget = block.program_name.isEmpty ? block.title : block.program_name
        return sessionHintCache.value(pid: block.pid, target: hintTarget) {
            let pids = descendantPIDs(of: block.pid)
            var allPaths: [String] = []
            for pid in pids {
                allPaths.append(contentsOf: openFilePaths(forPID: pid))
            }
            return extractAgentSessionHint(programName: hintTarget, openPaths: allPaths).map(conversationHint)
        }
    }

    /// Recursively discovers `rootPID` plus its descendant child processes via Darwin `PROC_PPID_ONLY`.
    public static func descendantPIDs(of rootPID: Int32, maxDepth: Int = 4, maxTotal: Int = 32) -> [Int32] {
        guard rootPID > 0 else { return [] }
        var seen = Set<Int32>([rootPID])
        var ordered: [Int32] = [rootPID]
        var frontier: [(pid: Int32, depth: Int)] = [(rootPID, 0)]

        while !frontier.isEmpty && ordered.count < maxTotal {
            let current = frontier.removeFirst()
            guard current.depth < maxDepth else { continue }
            for child in directChildPIDs(of: current.pid) {
                if seen.insert(child).inserted {
                    ordered.append(child)
                    frontier.append((child, current.depth + 1))
                    if ordered.count >= maxTotal { break }
                }
            }
        }
        return ordered
    }

    private static func directChildPIDs(of pid: Int32) -> [Int32] {
        let byteEstimate = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0)
        guard byteEstimate > 0 else { return [] }
        let count = Int(byteEstimate) / MemoryLayout<Int32>.stride + 16
        var pids = [Int32](repeating: 0, count: count)
        let actual = pids.withUnsafeMutableBytes { buf in
            proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), buf.baseAddress, Int32(buf.count))
        }
        guard actual > 0 else { return [] }
        let actualCount = Int(actual) / MemoryLayout<Int32>.stride
        return pids.prefix(actualCount).filter { $0 > 0 }
    }

    public static func openFilePaths(forPID pid: Int32) -> [String] {
        guard pid > 0 else { return [] }
        let byteEstimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard byteEstimate > 0 else { return [] }
        let count = Int(byteEstimate) / MemoryLayout<proc_fdinfo>.stride + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actual = fds.withUnsafeMutableBytes { buf in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buf.baseAddress, Int32(buf.count))
        }
        guard actual > 0 else { return [] }
        let actualCount = Int(actual) / MemoryLayout<proc_fdinfo>.stride

        var out: [String] = []
        out.reserveCapacity(actualCount)
        let expectedSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)

        for fd in fds.prefix(actualCount) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            let res = withUnsafeMutablePointer(to: &info) { ptr in
                proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, ptr, expectedSize)
            }
            guard res == expectedSize else { continue }
            let path = withUnsafePointer(to: &info.pvip.vip_path) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                    String(cString: cstr)
                }
            }
            if !path.isEmpty {
                out.append(path)
            }
        }
        return out
    }

    /// Pure parser extracting Antigravity / Codex / TRAE session IDs from open file descriptor paths.
    public static func extractAgentSessionHint(
        programName: String,
        openPaths: [String]
    ) -> DeckAgentSessionHint? {
        let low = programName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if low.contains("agy") || low.contains("antigravity") {
            // 1. Prefer explicit `/presence/<id>.lock`
            for rawPath in openPaths {
                let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
                if let range = norm.range(of: "/presence/") {
                    let tail = String(norm[range.upperBound...])
                    if tail.hasSuffix(".lock") {
                        let id = String(tail.dropLast(".lock".count))
                        if !id.isEmpty && !id.contains("/") {
                            return DeckAgentSessionHint(
                                agent: "agy",
                                sessionID: id,
                                dataDir: String(norm[..<range.lowerBound])
                            )
                        }
                    }
                }
            }
            // 2. Fallback to `/conversations/<id>.db(-wal|-shm)?`
            for rawPath in openPaths {
                let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
                if let range = norm.range(of: "/conversations/") {
                    var tail = String(norm[range.upperBound...])
                    for ext in ["-wal", "-shm"] where tail.hasSuffix(ext) {
                        tail = String(tail.dropLast(ext.count))
                    }
                    if tail.hasSuffix(".db") {
                        let id = String(tail.dropLast(".db".count))
                        if !id.isEmpty && !id.contains("/") {
                            return DeckAgentSessionHint(
                                agent: "agy",
                                sessionID: id,
                                dataDir: String(norm[..<range.lowerBound])
                            )
                        }
                    }
                }
            }
            // 3. Fallback to `/brain/<id>/...`
            for rawPath in openPaths {
                let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
                if let range = norm.range(of: "/brain/") {
                    let tail = String(norm[range.upperBound...])
                    let id = tail.split(separator: "/").first.map(String.init) ?? ""
                    if id.count >= 8 && id.contains("-") {
                        return DeckAgentSessionHint(
                            agent: "agy",
                            sessionID: id,
                            dataDir: String(norm[..<range.lowerBound])
                        )
                    }
                }
            }
        }

        if low.contains("codex") || low.contains("trae") {
            let agent = low.contains("trae") ? "traex" : "codex"
            for rawPath in openPaths {
                let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
                for marker in ["/thread-writer-locks/", "/thread-lifecycle-locks/"] {
                    if let range = norm.range(of: marker) {
                        let tail = String(norm[range.upperBound...])
                        if tail.hasSuffix(".lock") {
                            let id = String(tail.dropLast(".lock".count))
                            if id.count == 36 && !id.contains("/") {
                                return DeckAgentSessionHint(
                                    agent: agent,
                                    sessionID: id,
                                    dataDir: String(norm[..<range.lowerBound])
                                )
                            }
                        }
                    }
                }
            }
            for rawPath in openPaths {
                let norm = rawPath.replacingOccurrences(of: "\\", with: "/")
                if let sessRange = norm.range(of: "/sessions/") {
                    let fileName = URL(fileURLWithPath: norm).lastPathComponent
                    if fileName.hasPrefix("rollout-") && fileName.hasSuffix(".jsonl") {
                        let stem = String(fileName.dropLast(".jsonl".count))
                        if stem.count >= 36 {
                            let uuidCandidate = String(stem.suffix(36))
                            if uuidCandidate.count == 36 && uuidCandidate.filter({ $0 == "-" }).count == 4 {
                                return DeckAgentSessionHint(
                                    agent: agent,
                                    sessionID: uuidCandidate,
                                    dataDir: String(norm[..<sessRange.lowerBound])
                                )
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    /// The agy (Antigravity CLI) processes running in a tab.
    static func agyProcessIDs(block: DeckBlockSnapshot) -> [Int32] {
        guard block.pid > 0 else { return [] }
        return ([block.pid] + descendantPIDs(of: block.pid)).filter { pid in
            guard let exe = processArguments(pid: pid).first else { return false }
            let name = (exe as NSString).lastPathComponent.lowercased()
            return name == "agy" || name.contains("antigravity")
        }
    }

    // MARK: - Claude Code JSONL Discovery & Parsing

    /// Claude Code names a project's log directory after its path with every character that is
    /// not an ASCII letter or digit replaced by a dash: `/`, `.`, spaces, but also `_` and anything
    /// non-ASCII. It works on UTF-16 units, so a character outside the BMP becomes two dashes.
    /// The summary Claude Code writes when it compacts a conversation, for logs that lack the
    /// `isCompactSummary` marker.
    static func isClaudeCompactionSummary(_ text: String) -> Bool {
        text.hasPrefix("This session is being continued from a previous conversation that ran out of context")
    }

    /// Whether the terminal shows Claude Code compacting its context right now. The log only
    /// records a compaction once it is done, so the screen is the one place to see it in progress.
    public static func terminalShowsCompaction(_ plainTerminalText: String) -> Bool {
        plainTerminalText
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(14)
            .contains { $0.range(of: "compacting conversation", options: .caseInsensitive) != nil }
    }

    /// Claude Code waiting to retry a request that failed or got no answer, as its spinner line
    /// says ("✻ Waiting for API response · will retry in 0s · check your network"; earlier
    /// versions "⎿ API Error (…) · Retrying in 5 seconds… (attempt 2/10)"). The log records
    /// nothing until the request goes through or gives up.
    public struct APIRetry: Equatable, Sendable {
        /// Seconds until the next try, as last shown.
        public var seconds: Int?
        public var attempt: Int?
        public var maxAttempts: Int?
        /// Claude suggests checking the network.
        public var checkNetwork: Bool

        /// "等待 API 响应，3s 后重试 · 第 2/10 次 · 请检查网络"
        public var label: String {
            var out = "等待 API 响应"
            if let seconds { out += seconds > 0 ? "，\(seconds)s 后重试" : "，正在重试" }
            if let attempt { out += maxAttempts.map { " · 第 \(attempt)/\($0) 次" } ?? " · 第 \(attempt) 次" }
            if checkNetwork { out += " · 请检查网络" }
            return out
        }
    }

    public static func terminalAPIRetry(_ plainTerminalText: String) -> APIRetry? {
        let lines = plainTerminalText.suffix(8000).split(separator: "\n", omittingEmptySubsequences: true).suffix(24)
        for raw in lines.reversed() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            // Claude's own status line starts with its spinner glyph or "⎿", not with a word: a
            // reply that quotes these words is not one.
            guard let first = line.unicodeScalars.first, !CharacterSet.alphanumerics.contains(first) else { continue }
            let lowered = line.lowercased()
            let waiting = lowered.contains("waiting for api response")
            let retrying = lowered.range(of: #"retrying in \d+"#, options: .regularExpression) != nil
            guard waiting || retrying else { continue }
            func number(_ pattern: String) -> Int? {
                guard let range = lowered.range(of: pattern, options: .regularExpression) else { return nil }
                return Int(lowered[range].filter(\.isNumber))
            }
            var retry = APIRetry(
                seconds: number(#"retry(ing)? in \d+"#),
                attempt: nil,
                maxAttempts: nil,
                checkNetwork: lowered.contains("check your network")
            )
            if let range = lowered.range(of: #"attempt \d+(/\d+)?"#, options: .regularExpression) {
                let parts = lowered[range].dropFirst("attempt ".count).split(separator: "/")
                retry.attempt = parts.first.flatMap { Int($0) }
                retry.maxAttempts = parts.count > 1 ? Int(parts[1]) : nil
            }
            return retry
        }
        return nil
    }

    public static func encodeClaudeProjectDir(_ cwd: String) -> String {
        var out = String()
        out.reserveCapacity(cwd.utf16.count)
        for unit in cwd.utf16 {
            let isASCIIAlphanumeric = (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122)
            out.append(isASCIIAlphanumeric ? Character(UnicodeScalar(UInt8(unit))) : "-")
        }
        return out
    }

    public static func claudeProjectDirectories(
        cwd: String,
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [URL] {
        claudeProjectDirectories(cwd: cwd, configDir: claudeConfigDirectory(environment: [:], homeDir: homeDir))
    }

    /// Claude Code's config folder for a process with `environment`: its `CLAUDE_CONFIG_DIR`
    /// (`~`, `~/…` and a relative path from `homeDir`, as `ClaudeAgentAdapter.configDirectories`
    /// in Fugue), else `<homeDir>/.claude`.
    public static func claudeConfigDirectory(environment: [String: String], homeDir: String) -> URL {
        let home = URL(fileURLWithPath: homeDir, isDirectory: true)
        guard let raw = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return home.appendingPathComponent(".claude", isDirectory: true).standardizedFileURL
        }
        if raw == "~" { return home.standardizedFileURL }
        if raw.hasPrefix("~/") {
            return home.appendingPathComponent(String(raw.dropFirst(2)), isDirectory: true).standardizedFileURL
        }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL }
        return home.appendingPathComponent(raw, isDirectory: true).standardizedFileURL
    }

    /// The config folder process `pid` keeps Claude Code's files in, by its own environment
    /// (`processEnvironment`); `<homeDir>/.claude` when that cannot be read. `known` says whether
    /// it was read.
    static func claudeConfigDirectory(
        pid: Int32,
        homeDir: String,
        processEnvironment: (Int32) -> [String: String]?
    ) -> (url: URL, known: Bool) {
        let environment = processEnvironment(pid)
        return (claudeConfigDirectory(environment: environment ?? [:], homeDir: homeDir), environment != nil)
    }

    /// The config folder whose project log folder may stand in for an unregistered Claude Code's
    /// conversation: the one every process of `pids` whose environment was read uses (macOS
    /// withholds the shell's, never Claude Code's), when it keeps no `sessions/` at all (a Claude
    /// Code from before the registry). Nil otherwise: a Claude Code that keeps a registry and has
    /// not registered (yet) shows no conversation, never another session's.
    public static func claudeConfigDirectoryWithoutRegistry(
        pids: [Int32],
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        processEnvironment: (Int32) -> [String: String]? = DeckLocalTrackAReader.processEnvironment(pid:)
    ) -> URL? {
        var folder: URL?
        for pid in pids where pid > 0 {
            let config = claudeConfigDirectory(pid: pid, homeDir: homeDir, processEnvironment: processEnvironment)
            guard config.known else { continue }
            if let folder, folder.path != config.url.path { return nil }
            folder = config.url
        }
        guard let folder,
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent("sessions", isDirectory: true).path) else {
            return nil
        }
        return folder
    }

    public static func claudeProjectDirectories(cwd: String, configDir: URL) -> [URL] {
        let projectsRoot = configDir.appendingPathComponent("projects", isDirectory: true)
        let standardized = URL(fileURLWithPath: cwd).standardizedFileURL.path

        func mapChars(_ s: String, replaced: Set<Character>) -> String {
            var out = String()
            out.reserveCapacity(s.count)
            for ch in s {
                out.append(replaced.contains(ch) ? "-" : ch)
            }
            return out
        }

        let candidates = [
            // What Claude Code actually does; the rest are older guesses kept as fallbacks.
            encodeClaudeProjectDir(standardized),
            encodeClaudeProjectDir(cwd),
            mapChars(standardized, replaced: ["/", "\\", ":", ".", " "]),
            mapChars(cwd, replaced: ["/", "\\", ":", ".", " "]),
            mapChars(standardized, replaced: ["/", "\\", ":", "."]),
            mapChars(standardized, replaced: ["/", "\\", ":"])
        ]

        var seen = Set<String>()
        var dirs: [URL] = []
        for encoded in candidates where !encoded.isEmpty {
            if seen.insert(encoded).inserted {
                dirs.append(projectsRoot.appendingPathComponent(encoded, isDirectory: true))
            }
            if encoded.hasPrefix("-") {
                let noLead = String(encoded.dropFirst())
                if seen.insert(noLead).inserted {
                    dirs.append(projectsRoot.appendingPathComponent(noLead, isDirectory: true))
                }
            }
        }
        return dirs
    }

    public static func findClaudeJSONLByPID(
        pids: [Int32],
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        processEnvironment: (Int32) -> [String: String]? = DeckLocalTrackAReader.processEnvironment(pid:)
    ) -> URL? {
        guard let session = claudeRegisteredSession(pids: pids, homeDir: homeDir, processEnvironment: processEnvironment),
              session.exists else { return nil }
        return session.url
    }

    /// The session Claude Code registered for one of `pids` in that process's own config folder,
    /// `<CLAUDE_CONFIG_DIR or ~/.claude>/sessions/<pid>.json` (its environment, read with
    /// `processEnvironment`; `~/.claude` when that cannot be read), and where its log is, or will
    /// be once Claude Code writes it. A registration for the pid in another folder is another,
    /// ended process's.
    public static func claudeRegisteredSession(
        pids: [Int32],
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        processEnvironment: (Int32) -> [String: String]? = DeckLocalTrackAReader.processEnvironment(pid:)
    ) -> (url: URL, exists: Bool)? {
        for pid in pids where pid > 0 {
            let configDir = claudeConfigDirectory(pid: pid, homeDir: homeDir, processEnvironment: processEnvironment).url
            let sessionsDir = configDir.appendingPathComponent("sessions", isDirectory: true)
            let regURL = sessionsDir.appendingPathComponent("\(pid).json")
            guard let data = try? Data(contentsOf: regURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var sessionID = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sessionID.isEmpty,
                  var cwd = (obj["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else {
                continue
            }
            // The conversation was moved into a background job, which the terminal now shows
            // (`"parkedJobId"`). The job is a process of its own with its own session and log;
            // the terminal's registration keeps the session it started with, whose log stops
            // where the move happened.
            if let jobID = (obj["parkedJobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !jobID.isEmpty {
                if let job = claudeBackgroundJob(jobID, sessionsDir: sessionsDir) {
                    sessionID = job.sessionID
                    cwd = job.cwd ?? cwd
                } else if let logged = claudeLog(namedAfterJob: jobID, in: claudeProjectDirectories(cwd: cwd, configDir: configDir)) {
                    return (logged, true)
                }
            }
            let dirs = claudeProjectDirectories(cwd: cwd, configDir: configDir)
            for dir in dirs {
                let candidate = dir.appendingPathComponent("\(sessionID).jsonl")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return (candidate, true)
                }
            }
            if let first = dirs.first {
                return (first.appendingPathComponent("\(sessionID).jsonl"), false)
            }
        }
        return nil
    }

    /// The session of Claude Code's background job `jobID`, from the job process's registration.
    private static func claudeBackgroundJob(_ jobID: String, sessionsDir: URL) -> (sessionID: String, cwd: String?)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: sessionsDir.path) else { return nil }
        for name in names where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: sessionsDir.appendingPathComponent(name)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["jobId"] as? String) == jobID,
                  let sessionID = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sessionID.isEmpty else { continue }
            let cwd = (obj["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (sessionID, cwd?.isEmpty == false ? cwd : nil)
        }
        return nil
    }

    /// A job's id is the start of its session id: its log, when its registration is gone.
    private static func claudeLog(namedAfterJob jobID: String, in dirs: [URL]) -> URL? {
        for dir in dirs {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
            let matches = names.filter { $0.hasPrefix(jobID + "-") && $0.hasSuffix(".jsonl") }
            if matches.count == 1 { return dir.appendingPathComponent(matches[0]) }
        }
        return nil
    }

    public static func findClaudeJSONL(
        cwd: String,
        title: String,
        homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> URL? {
        findClaudeJSONL(cwd: cwd, title: title, configDir: claudeConfigDirectory(environment: [:], homeDir: homeDir))
    }

    /// The project's log in config folder `configDir` whose title matches the window's, else its
    /// newest: for a Claude Code that keeps no registry only (`claudeConfigDirectoryWithoutRegistry`).
    public static func findClaudeJSONL(cwd: String, title: String, configDir: URL) -> URL? {
        var jsonls: [URL] = []
        for projDir in claudeProjectDirectories(cwd: cwd, configDir: configDir) {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: projDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            let dirJsonls = items.filter { $0.pathExtension == "jsonl" }
            jsonls.append(contentsOf: dirJsonls)
            if !dirJsonls.isEmpty {
                break
            }
        }

        let sortedJsonls = jsonls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        guard !sortedJsonls.isEmpty else { return nil }

        let cleanedTitle = cleanClaudeWindowTitle(title)
        if !cleanedTitle.isEmpty {
            for candidate in sortedJsonls.prefix(15) {
                if let aiTitle = extractClaudeAITitle(at: candidate),
                   aiTitle.compare(cleanedTitle, options: [.caseInsensitive]) == .orderedSame {
                    return candidate
                }
            }
        }

        return sortedJsonls.first
    }

    private static func cleanClaudeWindowTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = s.unicodeScalars.first {
            if first == "✳" || first == "✻" || first == "•" || first == "·"
                || (first.value >= 0x2800 && first.value <= 0x28FF)
                || CharacterSet.whitespacesAndNewlines.contains(first) {
                s.removeFirst()
            } else {
                break
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractClaudeAITitle(at url: URL) -> String? {
        let lines = readTailLines(at: url, maxBytes: 48 * 1024)
        var latest: String?
        for line in lines {
            guard line.contains("aiTitle"),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "ai-title",
                  let t = obj["aiTitle"] as? String else {
                continue
            }
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                latest = trimmed
            }
        }
        return latest
    }

    /// Parsed turns by log file, reused for as long as the file on disk is unchanged. A refresh
    /// asks for the active conversation every few seconds, and parsing megabytes of JSONL again
    /// when nothing was appended is the bulk of Deck's background CPU.
    static let parsedTranscriptCache = DeckParsedTranscriptCache()
    /// Context usage meter cached by `(parser, file, statStamp)` so unchanged logs cost a single `stat()`.
    static let contextUsageCache = DeckFileStampCache<DeckTokenUsageSnapshot?>(maxEntries: 32)
    /// Process-tree open-FD session hint cache keyed by `(pid, target)` (positive hits only, short TTL
    /// so `/clear`, `/resume` and newly spawned agents opening their lock file are seen immediately).
    private static let sessionHintCache = DeckSessionHintCache(ttl: 1.2, maxEntries: 64)
    /// Directory walk cache for `findFileContaining(in:needle:suffix:)` verified with `fileExists`.
    private static let fileLookupCache = DeckFileLookupCache(maxEntries: 128)

    private struct ClaudeTailMeta: Sendable {
        let question: DeckClaudePendingQuestion?
        let tailLines: [String]?
    }

    /// The question pending at the end of a Claude Code log (and its last 512 KB of lines when
    /// the background-work check needs them), read only as far as the log grew
    /// (`DeckClaudeTailScans`).
    private static func cachedClaudeTailMeta(at url: URL, needsTailLines: Bool) -> ClaudeTailMeta {
        let read = DeckClaudeTailScans.shared.read(url, lines: needsTailLines)
        return ClaudeTailMeta(question: read.question, tailLines: read.lines)
    }

    /// How full Claude Code's context is, from its log: the newest main-conversation reply's
    /// usage (input, cache writes, cache reads and output, which all go into the next request).
    /// Codex reports this itself (`thread/tokenUsage/updated`); Claude Code only logs it.
    ///
    /// The log does not name the window. Claude Code's 5-family models (and any `[1m]` model)
    /// run with 1M tokens, as does any conversation already past 200K; others have 200K.
    public static func claudeContextUsage(at url: URL) -> DeckTokenUsageSnapshot? {
        contextUsageCache.value(parser: "claude", url: url) {
            DeckUsageScans.shared.usage(parser: "claude", url: url) { line -> DeckTokenUsageSnapshot? in
                guard line.contains("\"usage\""),
                      let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      obj["type"] as? String == "assistant", obj["isSidechain"] as? Bool != true,
                      let message = obj["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any] else { return nil }
                let model = message["model"] as? String ?? ""
                if model == "<synthetic>" { return nil }
                let input = usage["input_tokens"] as? Int ?? 0
                let created = usage["cache_creation_input_tokens"] as? Int ?? 0
                let cached = usage["cache_read_input_tokens"] as? Int ?? 0
                let output = usage["output_tokens"] as? Int ?? 0
                let used = input + created + cached + output
                guard used > 0 else { return nil }
                return DeckTokenUsageSnapshot(
                    usedTokens: used,
                    maxTokens: claudeContextWindow(model: model, used: used),
                    inputTokens: input + created + cached,
                    cachedInputTokens: cached,
                    outputTokens: output
                )
            }
        }
    }

    static func claudeContextWindow(model: String, used: Int) -> Int {
        let id = model.lowercased()
        if id.contains("[1m]") || used > 200_000 { return 1_000_000 }
        if let range = id.range(of: #"claude-(opus|sonnet|fable)-(\d+)"#, options: .regularExpression),
           let major = Int(id[range].split(separator: "-").last ?? ""), major >= 5 {
            return 1_000_000
        }
        return 200_000
    }

    /// The question Claude Code is asking and nobody answered yet, from the end of its log.
    public static func claudePendingQuestion(at url: URL) -> DeckClaudePendingQuestion? {
        cachedClaudeTailMeta(at: url, needsTailLines: false).question
    }

    public static func parseClaudeTranscript(at url: URL) -> [DeckTranscriptTurn]? {
        parseClaudeLog(at: url)?.turns
    }

    /// The end of a Claude Code log as turns, with where they start when the log has more.
    public static func parseClaudeLog(at url: URL) -> DeckParsedLog? {
        // A quick read of the end only is used once, before the usual read: not kept.
        if quickTailBytes != nil { return parseClaudeLogUncached(at: url) }
        return DeckIncrementalLogs.shared.log(ClaudeLogFold(url: url, sideChain: false), key: "claude|" + url.path, url: url)
    }

    /// The records of conversation branches left behind by a rewind (Esc Esc in Claude Code).
    /// Claude Code keeps them in the log: the prompt sent after the rewind starts a new branch from
    /// an earlier record, and the conversation is the path from the newest record back through
    /// `parentUuid`. A branch is left behind when it starts with a typed prompt and the newest
    /// record is not in it; records sharing a parent for other reasons (parallel tool results)
    /// stay.
    static func claudeAbandonedRecordIDs(_ lines: [String]) -> Set<String> {
        claudeAbandonedRecordIDs(records: lines.map(claudeRecord))
    }

    /// One log line as JSON, nil when it is not an object.
    static func claudeRecord(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// `claudeAbandonedRecordIDs` for lines already parsed: the reader parses each line once for
    /// both passes (parsing them twice was a quarter of a log's first read).
    static func claudeAbandonedRecordIDs(records: [[String: Any]?]) -> Set<String> {
        var graph = ClaudeBranchGraph()
        for record in records {
            if let record { graph.add(record, offset: 0) }
        }
        return graph.abandoned()
    }

    /// The records of a Claude Code log as a tree (each record's `parentUuid`), for
    /// `claudeAbandonedRecordIDs`; kept between reads of the log as it grows (`ClaudeLogFold`).
    struct ClaudeBranchGraph {
        struct Node {
            let parent: String?
            let isPrompt: Bool
            /// Where the record starts in the log.
            let offset: Int
        }
        private var nodes: [String: Node] = [:]
        private var children: [String: [String]] = [:]
        private var newest: String?
        /// Some record has two children or more.
        private var forked = false

        mutating func add(_ obj: [String: Any], offset: Int) {
            guard let uuid = obj["uuid"] as? String, (obj["isSidechain"] as? Bool) != true else { return }
            let parent = (obj["parentUuid"] as? String) ?? (obj["logicalParentUuid"] as? String)
            var isPrompt = false
            if (obj["type"] as? String) == "user", (obj["isMeta"] as? Bool) != true,
               let message = obj["message"] as? [String: Any] {
                if let text = message["content"] as? String {
                    isPrompt = !text.isEmpty
                } else if let blocks = message["content"] as? [[String: Any]] {
                    isPrompt = blocks.contains { ($0["type"] as? String) == "text" }
                        && !blocks.contains { ($0["type"] as? String) == "tool_result" }
                }
            }
            nodes[uuid] = Node(parent: parent, isPrompt: isPrompt, offset: offset)
            if let parent {
                children[parent, default: []].append(uuid)
                if !forked, (children[parent]?.count ?? 0) > 1 { forked = true }
            }
            // The side chat's record is written beside the conversation, not at its end.
            if obj["pluginRow"] == nil { newest = uuid }
        }

        func offset(of id: String) -> Int? { nodes[id]?.offset }

        func abandoned() -> Set<String> {
            guard let newest, forked else { return [] }
            var live: Set<String> = []
            var cursor: String? = newest
            while let id = cursor, let node = nodes[id], live.insert(id).inserted {
                cursor = node.parent
            }
            var abandoned: Set<String> = []
            for (_, kids) in children where kids.count > 1 {
                for kid in kids where !live.contains(kid) && nodes[kid]?.isPrompt == true {
                    var stack = [kid]
                    while let id = stack.popLast() {
                        guard abandoned.insert(id).inserted else { continue }
                        stack.append(contentsOf: children[id] ?? [])
                    }
                }
            }
            return abandoned
        }
    }

    /// A subagent's own conversation (`<session>/subagents/agent-<id>.jsonl`): every record of it
    /// is on the side chain the main conversation leaves out.
    public static func parseClaudeSubagentTranscript(at url: URL) -> [DeckTranscriptTurn]? {
        if quickTailBytes != nil { return parseClaudeLogUncached(at: url, sideChain: true)?.turns }
        return DeckIncrementalLogs.shared.log(ClaudeLogFold(url: url, sideChain: true), key: "claude-subagent|" + url.path, url: url)?.turns
    }

    /// - Parameter before: read the part of the log that ends there (a page of earlier
    ///   records), not the log's end.
    private static func parseClaudeLogUncached(at url: URL, sideChain: Bool = false, before: Int? = nil) -> DeckParsedLog? {
        foldWhole(ClaudeLogFold(url: url, sideChain: sideChain), window: readLogWindow(at: url, before: before))
    }

    /// Whether a Claude Code `thinking` block is a remark to the reader rather than a thought.
    /// Claude Code (2.1.309-2.1.340 seen) records the short notes its model writes between tool
    /// calls as `thinking` blocks ending in a blank line; the reasoning itself is stored empty.
    /// Same rule as the server's `is_claude_interim_note` (`fugue-conversations`'s `dual_track.rs`).
    static func isClaudeInterimNote(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && raw.hasSuffix("\n\n") && trimmed.count <= 2000
    }

    private static func extractClaudeToolResultText(_ content: Any?) -> String {
        if let str = content as? String {
            return str
        }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { item -> String? in
                if let t = item["text"] as? String { return t }
                if (item["type"] as? String) == "image" { return "[图片]" }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }

    /// What Claude Code records when its model's safeguards stop a reply, as a row of the
    /// conversation: on screen it was a dialog ("Session paused") or a line that is gone once
    /// the session goes on.
    /// - `model_refusal_fallback` (warning): the session was flagged and another model answers
    ///   ("Opus 5.5's safeguards flagged this session. … Details: `[frontier_llm]`"): an error row.
    /// - `informational` notice "Opus 5.5's safeguards stopped the response above · continuing
    ///   once with that noted": a marker between the turns.
    /// Other system records (turn durations, hook summaries, recaps) are Claude's bookkeeping.
    static func claudeSafeguardNotice(_ obj: [String: Any]) -> (kind: DeckTurnKind, text: String)? {
        let content = ((obj["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return nil }
        switch obj["subtype"] as? String {
        case "model_refusal_fallback":
            return (.system, content)
        case "informational" where content.contains("safeguards stopped the response"):
            return (.notice, "安全防护拦下了上面的回复 · 已继续")
        default:
            return nil
        }
    }

    /// "/model opus" from Claude Code's record of a slash command
    /// (`<command-name>/model</command-name> … <command-args>opus</command-args>`; the tags come in
    /// either order).
    /// The images among a Claude Code message's content blocks
    /// (`{"type":"image","source":{"type":"base64","media_type":…,"data":…}}`), found in its log.
    static func claudeImages(in blocks: [[String: Any]], logPath: String) -> [DeckTurnImage] {
        blocks.compactMap { block -> DeckTurnImage? in
            guard (block["type"] as? String) == "image", let source = block["source"] as? [String: Any] else { return nil }
            switch source["type"] as? String {
            case "base64":
                guard let data = source["data"] as? String else { return nil }
                return DeckTurnImages.shared.image(base64: data, mediaType: source["media_type"] as? String, logPath: logPath)
            case "file", "path":
                guard let path = (source["path"] as? String) ?? (source["file_path"] as? String) else { return nil }
                return DeckTurnImages.shared.image(file: path)
            default:
                return nil
            }
        }
    }

    static func claudeSlashCommand(_ raw: String) -> String? {
        guard let name = taggedText("command-name", in: raw), !name.isEmpty else { return nil }
        let command = name.hasPrefix("/") ? name : "/" + name
        let args = taggedText("command-args", in: raw) ?? ""
        return args.isEmpty ? command : command + " " + args
    }

    /// The text of a prompt the user sent while Claude was working
    /// (`{"type":"queued_command","commandMode":"prompt","prompt":…}`). Background task
    /// notifications come the same way and are not the user's.
    static func claudeInjectedPrompt(_ attachment: Any?) -> String? {
        guard let a = attachment as? [String: Any],
              (a["type"] as? String) == "queued_command",
              (a["commandMode"] as? String) == "prompt",
              ((a["origin"] as? [String: Any])?["kind"] as? String).map({ $0 == "human" }) ?? true else { return nil }
        let text: String
        if let str = a["prompt"] as? String {
            text = str
        } else if let blocks = a["prompt"] as? [[String: Any]] {
            let parts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            text = parts.isEmpty && blocks.contains(where: { $0["type"] as? String == "image" }) ? "[图片]" : parts.joined(separator: "\n")
        } else {
            return nil
        }
        let cleaned = cleanClaudeUserText(text)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The prompt a skill or custom command expands into, which Claude Code logs as a meta user
    /// message right after the command. Its bookkeeping (`<local-command-caveat>` and the like) is
    /// tagged and is not one.
    static func isClaudeCommandExpansion(_ message: Any?) -> Bool {
        guard let message = message as? [String: Any] else { return false }
        let text: String
        if let str = message["content"] as? String {
            text = str
        } else if let blocks = message["content"] as? [[String: Any]] {
            text = blocks.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("<")
    }

    /// `/model` and `/effort`, with or without arguments.
    static func isClaudeSettingCommand(_ command: String) -> Bool {
        let name = command.split(separator: " ", maxSplits: 1).first.map(String.init) ?? command
        return name == "/model" || name == "/effort"
    }

    /// What a local slash command printed, without colours.
    static func claudeLocalCommandOutput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<local-command-stdout>") || trimmed.hasPrefix("<local-command-stderr>") else { return nil }
        let body = taggedText("local-command-stdout", in: trimmed) ?? taggedText("local-command-stderr", in: trimmed) ?? ""
        return DeckTranscriptFallback.stripANSI(body)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static func taggedText(_ tag: String, in raw: String) -> String? {
        guard let open = raw.range(of: "<\(tag)>"),
              let close = raw.range(of: "</\(tag)>", range: open.upperBound..<raw.endIndex) else { return nil }
        return raw[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanClaudeUserText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let noisePrefixes = [
            "<local-command-caveat>",
            "<local-command-stdout>",
            "<local-command-stderr>",
            "<command-name>",
            "<command-message>",
            "<system-reminder>"
        ]
        if noisePrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return ""
        }
        return trimmed
    }

    // MARK: - Antigravity (`agy`) Transcript Parsing

    public static func parseAntigravityTranscript(at url: URL) -> [DeckTranscriptTurn]? {
        parseAntigravityLog(at: url)?.turns
    }

    /// The end of agy's log as turns, with where they start when the log has more.
    public static func parseAntigravityLog(at url: URL) -> DeckParsedLog? {
        if quickTailBytes != nil { return parseAntigravityLogUncached(at: url) }
        // Which of the two sibling logs is read depends on which exist.
        let chosen = antigravityLogURL(url)
        return DeckIncrementalLogs.shared.log(AntigravityLogFold(rawArguments: antigravityLogIsFull(chosen)),
                                              key: "agy|" + chosen.path, url: chosen)
    }

    /// agy's full transcript of a conversation: every record whole, tool arguments as JSON values.
    static let antigravityFullLogName = "transcript_full.jsonl"
    /// Its compact sibling: the same records, but every string longer than about 4 KB cut to its
    /// head and tail around `<truncated N bytes>` (a long reply showed that marker in its middle,
    /// user report 2026-12-20), and every tool argument JSON-encoded into a string.
    static let antigravityCompactLogName = "transcript.jsonl"

    /// Which of agy's two sibling logs is read: the full one beside `url` when it exists, else
    /// the compact one; `url` itself when it is neither and exists. The server goes by the same
    /// rule (`fugue_agents::logs::agy::transcript_in`, `deck_log::agy::log_path`).
    static func antigravityLogURL(_ url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let fullURL = dir.appendingPathComponent(antigravityFullLogName)
        let compactURL = dir.appendingPathComponent(antigravityCompactLogName)
        if FileManager.default.fileExists(atPath: fullURL.path) {
            return fullURL
        }
        if FileManager.default.fileExists(atPath: compactURL.path) {
            return compactURL
        }
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return fullURL
    }

    /// Whether `url` is agy's full log, whose tool arguments are JSON values rather than strings.
    static func antigravityLogIsFull(_ url: URL) -> Bool {
        url.lastPathComponent == antigravityFullLogName
    }

    private static func parseAntigravityLogUncached(at url: URL, before: Int? = nil) -> DeckParsedLog? {
        let chosen = antigravityLogURL(url)
        return foldWhole(AntigravityLogFold(rawArguments: antigravityLogIsFull(chosen)), window: readLogWindow(at: chosen, before: before))
    }

    private static func stripUserRequestTags(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let startRange = text.range(of: "<USER_REQUEST>"),
           let endRange = text.range(of: "</USER_REQUEST>"),
           endRange.lowerBound >= startRange.upperBound {
            text = String(text[startRange.upperBound..<endRange.lowerBound])
        } else {
            if let metaStart = text.range(of: "<ADDITIONAL_METADATA>") {
                text = String(text[..<metaStart.lowerBound])
            }
            if text.hasPrefix("<USER_REQUEST>") {
                text = String(text.dropFirst("<USER_REQUEST>".count))
            }
            if let endTag = text.range(of: "</USER_REQUEST>") {
                text = String(text[..<endTag.lowerBound])
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An argument as the model wrote it, as text. The compact log JSON-encodes each argument
    /// into a string (`"\"a.rs\""`, `"30"`, `"[{…}]"`), decoded here; the full log
    /// (`rawArguments`) keeps the value itself: a string as it is, any other value as its JSON
    /// (`antigravityJSONText`).
    private static func antigravityArg(_ args: [String: Any]?, _ key: String, rawArguments: Bool) -> String? {
        guard let value = args?[key] else { return nil }
        let text: String?
        if rawArguments {
            text = antigravityJSONText(value)
        } else {
            text = (value as? String).map(unwrapJSONStringLiteral)
        }
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// An argument holding JSON (a list of edits, an MCP call's arguments): the value itself in
    /// the full log (`rawArguments`), the JSON its string holds in either.
    private static func antigravityJSONArg(_ args: [String: Any]?, _ key: String, rawArguments: Bool) -> Any? {
        if rawArguments, let value = args?[key], value is [Any] || value is [String: Any] {
            return value
        }
        return antigravityArg(args, key, rawArguments: rawArguments)
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    /// A JSON value of the full log as text, as the server writes it (`serde_json`): a string as
    /// it is, a number or a boolean as JSON writes it, a list or an object as compact JSON with
    /// its keys sorted. Nil for null.
    static func antigravityJSONText(_ value: Any) -> String? {
        switch value {
        case let string as String:
            return string
        case is NSNull:
            return nil
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        default:
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// What an Antigravity tool call means. `rawArguments`: the arguments are the full log's,
    /// kept as JSON values (`antigravityArg`).
    static func antigravityTool(name: String, args: [String: Any]?, rawArguments: Bool = false) -> DeckToolSummary {
        func antigravityArg(_ args: [String: Any]?, _ key: String) -> String? {
            DeckLocalTrackAReader.antigravityArg(args, key, rawArguments: rawArguments)
        }
        var tool = DeckToolSummary(name: name, detail: summarizeAntigravityToolArgs(args, rawArguments: rawArguments))
        switch name {
        case "edit_file", "replace_file_content":
            guard let path = antigravityArg(args, "Path") ?? antigravityArg(args, "TargetFile") else { break }
            var pairs: [(String, String)] = []
            if let target = antigravityArg(args, "Target"), let replacement = antigravityArg(args, "Replacement") {
                pairs.append((target, replacement))
            } else if let edits = antigravityJSONArg(args, "Edits", rawArguments: rawArguments) as? [[String: Any]] {
                pairs = edits.compactMap { e in
                    guard let t = (e["Target"] ?? e["TargetContent"]) as? String,
                          let r = (e["Replacement"] ?? e["ReplacementContent"]) as? String else { return nil }
                    return (t, r)
                }
            }
            tool.detail = path
            if !pairs.isEmpty {
                tool.fileChanges = [DeckToolFileChange(path: path, status: .modified,
                                                       hunks: pairs.map { DeckToolFileChange.replacementHunk(old: $0.0, new: $0.1) })]
            }
        case "write_file", "write_to_file":
            guard let path = antigravityArg(args, "Path") ?? antigravityArg(args, "TargetFile") else { break }
            tool.detail = path
            if let content = antigravityArg(args, "Content") ?? antigravityArg(args, "CodeContent") {
                tool.fileChanges = [DeckToolFileChange(path: path, status: .added,
                                                       hunks: [DeckToolFileChange.replacementHunk(old: "", new: String(content.prefix(20_000)))])]
            }
        case "update_steps":
            let steps = (args?["steps"] as? [[String: Any]])
                ?? antigravityJSONArg(args, "steps", rawArguments: rawArguments) as? [[String: Any]]
                ?? []
            tool.todos = steps.compactMap { step in
                guard let title = step["title"] as? String else { return nil }
                let status = (step["status"] as? String) ?? "pending"
                return DeckToolTodo(text: title, status: status == "done" ? "completed" : status)
            }
            tool.detail = "\(steps.count) 个步骤"
        case "call_mcp_tool":
            let server = antigravityArg(args, "ServerName") ?? ""
            let toolName = antigravityArg(args, "ToolName") ?? ""
            tool.name = "mcp_" + [server, toolName].filter { !$0.isEmpty }.joined(separator: ".")
            tool.detail = summarizeAntigravityToolArgs(antigravityJSONArg(args, "Arguments", rawArguments: rawArguments) as? [String: Any],
                                                       rawArguments: rawArguments)
        case "manage_task":
            tool.detail = [antigravityArg(args, "Action"), antigravityArg(args, "TaskId")].compactMap { $0 }.joined(separator: " ")
        case "send_message":
            tool.detail = antigravityArg(args, "Recipient").map { "→ \($0.prefix(8))" } ?? ""
            tool.hint = antigravityArg(args, "Message").map { String($0.prefix(600)) }
        case "schedule":
            tool.detail = [antigravityArg(args, "DurationSeconds").map { "\($0)s 后" }, antigravityArg(args, "Prompt")]
                .compactMap { $0 }.joined(separator: " · ")
        case "generate_image":
            tool.detail = antigravityArg(args, "ImageName") ?? antigravityArg(args, "Prompt") ?? ""
            tool.hint = antigravityArg(args, "Prompt")
        case "exit_plan_mode", "enter_plan_mode":
            tool.detail = name == "exit_plan_mode" ? "计划" : "进入计划模式"
            tool.output = antigravityArg(args, "plan") ?? antigravityArg(args, "reason")
        case "finish":
            tool.detail = "提交结果"
            // The full log keeps an object result (a subagent's structured answer) as one: shown
            // as its JSON, as the compact log's string of it was.
            let result = args?["result"]
            let text = rawArguments && (result is [Any] || result is [String: Any])
                ? result.flatMap(antigravityJSONText)
                : result as? String
            tool.output = text.map { String($0.prefix(4000)) }
        case "invoke_subagent":
            tool.detail = antigravityArg(args, "Role") ?? antigravityArg(args, "TypeName") ?? "子代理"
            tool.hint = antigravityArg(args, "Prompt").map { String($0.prefix(600)) }
            tool.resultSummary = antigravityArg(args, "TypeName")
        default:
            break
        }
        return tool
    }

    /// A result without its "Created At"/"Completed At" bookkeeping.
    private static func antigravityResultText(_ raw: String) -> String {
        raw.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("Created At: ") && !$0.hasPrefix("Completed At: ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Command exited with code 1.\n\nCommand output:\n…" as the code and the output.
    private static func antigravityCommandResult(_ text: String) -> (Int?, String) {
        guard let range = text.range(of: "Command exited with code ") else { return (nil, text) }
        let code = Int(text[range.upperBound...].prefix { $0.isNumber || $0 == "-" })
        var rest = String(text[range.upperBound...])
        if let out = rest.range(of: "Command output:") { rest = String(rest[out.upperBound...]) } else { rest = "" }
        return (code, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `[Message] … sender=<conversation>/task-N … content=Task id "<…>/task-N" finished with result:\n…`.
    private static func antigravityTaskFinishes(_ content: String) -> [(taskID: String, result: String)] {
        content.components(separatedBy: "[Message] ").compactMap { message in
            guard let start = message.range(of: "content=Task id \""),
                  let close = message.range(of: "\" finished with result:", range: start.upperBound..<message.endIndex) else { return nil }
            let taskID = String(message[start.upperBound..<close.lowerBound])
            var result = String(message[close.upperBound...])
            if let end = result.range(of: "</SYSTEM_MESSAGE>") { result = String(result[..<end.lowerBound]) }
            return (taskID, antigravityResultText(result))
        }
    }

    /// The first of a few telling arguments, else the generic pick. `rawArguments`: the
    /// arguments are the full log's, not JSON-encoded (`antigravityArg`).
    private static func summarizeAntigravityToolArgs(_ args: [String: Any]?, rawArguments: Bool) -> String {
        guard let args else { return "" }
        let preferredKeys = ["toolSummary", "CommandLine", "Path", "Target", "query", "summary", "path"]
        for key in preferredKeys {
            guard let raw = args[key] else { continue }
            if let str = raw as? String {
                let unwrapped = (rawArguments ? str : unwrapJSONStringLiteral(str)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !unwrapped.isEmpty {
                    return truncate(unwrapped, maxChars: 140)
                }
            }
        }
        return summarizeDictionaryInput(args)
    }

    private static func unwrapJSONStringLiteral(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else {
            return trimmed
        }
        if let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            return decoded
        }
        return String(trimmed.dropFirst().dropLast())
    }

    // MARK: - Codex / TRAE JSONL Parsing

    public static func parseCodexTranscript(at url: URL) -> [DeckTranscriptTurn]? {
        parseCodexLog(at: url)?.turns
    }

    /// The end of a Codex / TRAE rollout as turns, with where they start when it has more.
    public static func parseCodexLog(at url: URL) -> DeckParsedLog? {
        if quickTailBytes != nil { return parseCodexLogUncached(at: url) }
        return DeckIncrementalLogs.shared.log(CodexLogFold(url: url), key: "codex|" + url.path, url: url)
    }

    private static func parseCodexLogUncached(at url: URL, before: Int? = nil) -> DeckParsedLog? {
        foldWhole(CodexLogFold(url: url), window: readLogWindow(at: url, before: before))
    }

    private static func codexInt(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let s = raw as? String { return Int(s) }
        if let d = raw as? Double { return Int(d) }
        return nil
    }

    /// `duration_ms`, or the `{secs, nanos}` newer logs write.
    private static func codexDurationMs(_ item: [String: Any]) -> Int? {
        if let ms = codexInt(item["duration_ms"]) { return ms }
        guard let d = item["duration"] as? [String: Any] else { return nil }
        let ms = (codexInt(d["secs"]) ?? 0) * 1000 + (codexInt(d["nanos"]) ?? 0) / 1_000_000
        return ms > 0 ? ms : nil
    }

    /// The text an MCP tool returned (`{content: [{type: text, text}]}`), or its error.
    private static func codexMcpResultText(_ raw: Any?) -> String? {
        if let s = raw as? String { return s.isEmpty ? nil : s }
        guard let dict = raw as? [String: Any] else { return nil }
        if let message = dict["message"] as? String { return message }
        let text = ((dict["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private static func codexCommandText(_ raw: Any?) -> String {
        if let str = raw as? String { return str }
        guard let parts = raw as? [String], !parts.isEmpty else { return "" }
        if parts.count >= 3, ["-lc", "-c"].contains(parts[parts.count - 2]) {
            return parts[parts.count - 1]
        }
        return parts.joined(separator: " ")
    }

    /// The images of a Codex / TRAE user message: those the model was given in the
    /// `response_item` just before it (`latestInput`, taken), else the message's own parts
    /// (`image` with a data URL, `local_image` with a file that still exists) or, in older logs,
    /// its `images` / `local_images`. TRAE uploads pasted images and logs only the upload's key:
    /// none of those can be shown.
    static func codexUserImages(
        parts: [[String: Any]],
        dataURLs: [String],
        localPaths: [String],
        turnID: String?,
        latestInput: inout (turnID: String?, images: [DeckTurnImage])?,
        logPath: String
    ) -> [DeckTurnImage] {
        let imageParts = parts.filter {
            ["local_image", "localImage", "image", "input_image"].contains(($0["type"] as? String) ?? "")
        }
        let expected = imageParts.count + dataURLs.count + localPaths.count
        guard expected > 0 else { return [] }
        if let input = latestInput, !input.images.isEmpty,
           input.turnID == nil || turnID == nil || input.turnID == turnID {
            latestInput = nil
            return Array(input.images.prefix(expected))
        }
        var found: [DeckTurnImage] = []
        for part in imageParts {
            if let url = (part["image_url"] as? String) ?? (part["url"] as? String) {
                if let image = DeckTurnImages.shared.image(dataURL: url, logPath: logPath) { found.append(image) }
            } else if let path = part["path"] as? String, let image = DeckTurnImages.shared.image(file: path) {
                found.append(image)
            }
        }
        for url in dataURLs {
            if let image = DeckTurnImages.shared.image(dataURL: url, logPath: logPath) { found.append(image) }
        }
        for path in localPaths {
            if let image = DeckTurnImages.shared.image(file: path) { found.append(image) }
        }
        return found
    }

    private static func extractCodexJoinedText(_ value: Any?) -> String {
        if let str = value as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let strs = value as? [String] {
            return strs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        if let objs = value as? [[String: Any]] {
            return objs.compactMap { o -> String? in
                let t = (o["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (t?.isEmpty ?? true) ? nil : t
            }.joined(separator: "\n")
        }
        return ""
    }

    // MARK: - Reasoning that narrates

    /// Whether one model step's reasoning is that step's narration: what the agent tells the
    /// reader it is doing, shown as prose between its tool calls like Claude's remarks and
    /// Codex's commentary, not as a thought folded into the calls.
    ///
    /// It is when the step says nothing else (no text beside its calls) and the reasoning is a
    /// summary written for the reader rather than the chain of thought itself. Gemini only ever
    /// returns such summaries ("**Clarifying Understanding**\n\nI'm focusing on…"; Antigravity
    /// keeps them without the bold title), and OpenAI's summaries come in the same titled shape.
    /// Claude's and Kimi's reasoning is the thinking itself and stays a thought row; so does a
    /// summary beside words of the step's own, which are its narration (as in Codex).
    /// A reply of agy's as Fugue Agents shows it. agy's swarm tools return `open_board` ("Run
    /// /swarm board (default shortcut alt+s) to open the live board."), a hint about its terminal
    /// UI, and Gemini often copies it into its reply word for word; there is no such board here,
    /// so those lines are left out (as `without_board_hint` does on the server).
    static func antigravityReplyText(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func isHint(_ line: Substring) -> Bool {
            let line = line.trimmingCharacters(in: .whitespaces)
            var end = line[...]
            while end.hasSuffix(".") { end = end.dropLast() }
            return line.hasPrefix("Run /swarm board") && end.hasSuffix("to open the live board")
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.contains(where: isHint) else { return text }
        return lines.filter { !isHint($0) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func reasoningIsNarration(_ reasoning: String, model: String?, stepHasText: Bool) -> Bool {
        guard !stepHasText else { return false }
        let text = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        // Antigravity's stand-in when the model gave no summary.
        guard !text.isEmpty, text != "I'm thinking through how to approach this." else { return false }
        let firstLine = text.prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
        let titled = firstLine.count > 4 && firstLine.hasPrefix("**") && firstLine.hasSuffix("**")
            && !firstLine.dropFirst(2).dropLast(2).contains("**")
        return titled || (model?.lowercased().contains("gemini") ?? false)
    }

    // MARK: - Chronological Assistant Step Merging

    /// Appends chronological steps into the current trailing `.assistant` turn (or creates a new one),
    /// automatically promoting any `.text` step that precedes a subsequent `.thinking` or `.tool` step
    /// into `.commentary`, and maintaining synchronized `thinking`, `tools`, and `text` fields.
    public static func appendOrMergeAssistantSteps(
        _ newSteps: [DeckTimelineStep],
        prefix: String,
        seq: inout Int,
        into turns: inout [DeckTranscriptTurn]
    ) {
        guard !newSteps.isEmpty else { return }

        var combinedSteps: [DeckTimelineStep]
        let existingID: String
        var model: String?
        var effort: String?
        var logOffset: Int?
        if let last = turns.last, last.kind == .assistant {
            combinedSteps = last.resolvedSteps
            existingID = last.id
            model = last.model
            effort = last.effort
            logOffset = last.logOffset
            turns.removeLast()
        } else {
            seq += 1
            combinedSteps = []
            existingID = "\(prefix)-a-\(seq)"
        }

        for step in newSteps {
            if step.kind == .thinking || step.kind == .tool {
                for idx in combinedSteps.indices where combinedSteps[idx].kind == .text {
                    combinedSteps[idx].kind = .commentary
                }
            }
            if step.kind == .thinking,
               let text = step.text,
               let prevText = combinedSteps.last(where: { $0.kind == .thinking })?.text,
               prevText == text {
                continue
            }
            combinedSteps.append(step)
        }

        // Also promote any .text that sits before a later .thinking/.tool inside newSteps themselves
        if let lastNonTextIdx = combinedSteps.lastIndex(where: { $0.kind == .thinking || $0.kind == .tool }) {
            for idx in combinedSteps.indices where idx < lastNonTextIdx && combinedSteps[idx].kind == .text {
                combinedSteps[idx].kind = .commentary
            }
        }

        let allThinking = combinedSteps
            .filter { $0.kind == .thinking }
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let allTools = combinedSteps
            .filter { $0.kind == .tool }
            .compactMap(\.tool)
        let finalTexts = combinedSteps
            .filter { $0.kind == .text }
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var mergedTurn = DeckTranscriptTurn(
            id: existingID,
            kind: .assistant,
            text: truncateMessage(finalTexts.joined(separator: "\n\n")),
            thinking: allThinking.isEmpty ? nil : truncate(allThinking.joined(separator: "\n\n"), maxChars: 4000),
            tools: allTools,
            steps: combinedSteps
        )
        mergedTurn.model = model
        mergedTurn.effort = effort
        mergedTurn.logOffset = logOffset
        turns.append(mergedTurn)
    }

    // MARK: - Shared Helpers

    private static func findFileContaining(in root: URL, needle: String, suffix: String) -> URL? {
        guard !needle.isEmpty else { return nil }
        return fileLookupCache.lookup(root: root, needle: needle, suffix: suffix) {
            var stack: [URL] = [root]
            var steps = 0
            while !stack.isEmpty && steps < 250 {
                let cur = stack.removeLast()
                steps += 1
                guard let items = try? FileManager.default.contentsOfDirectory(
                    at: cur,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: []
                ) else { continue }

                for item in items {
                    let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    if isDir {
                        stack.append(item)
                    } else {
                        let name = item.lastPathComponent
                        if name.contains(needle) && name.hasSuffix(suffix) {
                            return item
                        }
                    }
                }
            }
            return nil
        }
    }

    static func summarizeDictionaryInput(_ dict: [String: Any]?) -> String {
        guard let dict else { return "" }
        let keys = ["command", "CommandLine", "file_path", "path", "Path", "pattern", "query", "url", "description",
                    "intention", "action", "prompt", "name"]
        for key in keys {
            if let v = dict[key] as? String {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return truncate(trimmed, maxChars: 140)
                }
            }
        }
        return ""
    }

    private static func readTailLines(at url: URL, maxBytes: Int) -> [String] {
        readTailRecords(at: url, maxBytes: maxBytes).records.map(\.line)
    }

    /// One line of a log together with where it starts in the file.
    struct TailRecord {
        let offset: Int
        let line: String
    }

    /// The end of a log, split into whole lines, back to where the lines hold `maxBytes`.
    ///
    /// Each line carries its byte offset in the file. Turn and step ids are derived from that
    /// offset, so they stay the same from one read to the next while the log is only appended to.
    /// Numbering the lines of the window instead gave every turn and step a new id each time the
    /// window moved, which for a log longer than the window was on every refresh: the whole
    /// conversation was torn down and rebuilt, and the saved scroll position pointed at nothing.
    ///
    /// Images inside a line (screenshots in tool results, a megabyte each) are cut out before the
    /// line counts against the window: nothing shown reads them, and counted whole, a few
    /// screenshots filled the window and the conversation lost all but its last messages. At
    /// most `maxReadBytes` of the file is read.
    ///
    /// - Parameter before: the part of the log that ends there (where a line starts), instead of
    ///   the log's end: a page of earlier records.
    private static func readTailRecords(at url: URL, maxBytes: Int, before: Int? = nil) -> (records: [TailRecord], truncated: Bool) {
        let read = readTail(at: url, maxBytes: maxBytes, before: before, quantum: nil)
        return (read.records, read.truncated)
    }

    /// What `readTail` read.
    struct TailRead {
        var records: [TailRecord] = []
        /// Each record's length without images, as it counted against the window.
        var kept: [Int] = []
        /// There are records before them.
        var truncated = false
        /// The read stopped at `maxReadBytes` before the lines held `maxBytes`.
        var capped = false
        /// The last record is a line still being written (no newline after it yet).
        var lastIsPartial = false
        /// Where the read ended: the file's end, or `before`.
        var end = 0
    }

    /// `readTailRecords`, telling more. With a `quantum`, the window starts at the first line at
    /// or after the multiple of `quantum` at or before where it would start: it then stays where it
    /// is while the log grows, up to `quantum` bytes (`DeckIncrementalLogs`).
    static func readTail(at url: URL, maxBytes: Int, before: Int?, quantum: Int?) -> TailRead {
        var result = TailRead()
        guard let fh = try? FileHandle(forReadingFrom: url) else { return result }
        defer { try? fh.close() }
        let fileEnd = Int((try? fh.seekToEnd()) ?? 0)
        let endOffset = before.map { min($0, fileEnd) } ?? fileEnd
        result.end = endOffset
        guard endOffset > 0 else { return result }
        if (try? fh.seek(toOffset: UInt64(endOffset - 1))) != nil, let last = try? fh.read(upToCount: 1) {
            result.lastIsPartial = last.first != 0x0A
        }

        var reversed: [TailRecord] = []
        var keptReversed: [Int] = []
        var kept = 0
        /// The not yet split start of what has been read; it begins at file offset `pendingStart`.
        var pending = Data()
        var pendingStart = endOffset
        var full = false
        /// Once set (`quantum`): lines are taken back to here, no further.
        var floor: Int?
        var reachedFloor = false
        func emit(_ bytes: Data, at offset: Int) {
            guard !bytes.isEmpty else { return }
            let slim = withoutInlineImages(bytes, lineOffset: offset)
            reversed.append(TailRecord(offset: offset, line: String(decoding: slim, as: UTF8.self)))
            keptReversed.append(slim.count)
            kept += slim.count
            full = kept >= maxBytes
        }
        /// Takes the lines `pending` holds whole after the newlines at `newlines`, latest first.
        func split(_ newlines: [Int]) {
            var lineEnd = pending.count
            for newline in newlines.reversed() {
                let offset = pendingStart + newline + 1
                if let floor, offset < floor {
                    reachedFloor = true
                    break
                }
                emit(pending.subdata(in: (newline + 1)..<lineEnd), at: offset)
                lineEnd = newline
                if floor == nil && full { break }
            }
            pending = pending.subdata(in: 0..<lineEnd)
        }
        func readChunk() -> Bool {
            let chunkStart = max(0, pendingStart - min(readChunkBytes, max(64 * 1024, maxBytes)))
            try? fh.seek(toOffset: UInt64(chunkStart))
            let chunk = (try? fh.read(upToCount: pendingStart - chunkStart)) ?? Data()
            guard !chunk.isEmpty else { return false }
            // Whole lines are those after a newline; what comes before the first newline may be
            // the end of a line that starts in the part not read yet. Only the new chunk can hold
            // newlines: `pending` has none.
            let newlines = positions(of: 0x0A, in: chunk)
            pending = chunk + pending
            pendingStart = chunkStart
            split(newlines)
            return true
        }
        var stopped = false
        while !full && pendingStart > 0 && endOffset - pendingStart < maxReadBytes {
            guard readChunk() else { stopped = true; break }
        }
        // The file's first line has no newline before it.
        if !full && pendingStart == 0 {
            emit(pending, at: 0)
            pending = Data()
        }
        result.capped = !full && (pendingStart > 0 || stopped)
        if let quantum, full, !result.capped, let start = reversed.last?.offset {
            floor = (start / quantum) * quantum
            // The chunk where the window filled can hold more lines; then further back.
            split(positions(of: 0x0A, in: pending))
            while !reachedFloor && pendingStart > 0 {
                guard readChunk() else { break }
            }
            if !reachedFloor && pendingStart == 0 && floor == 0 {
                emit(pending, at: 0)
                pending = Data()
            }
        }
        result.records = reversed.reversed()
        result.kept = keptReversed.reversed()
        result.truncated = pendingStart > 0 || !pending.isEmpty
        if before != nil { result.lastIsPartial = false }
        return result
    }

    /// The window of a log's end its usual read parses, as `readTail` with `windowQuantum` sets it.
    static func readEndWindow(at url: URL) -> TailRead {
        let limits = endWindowLimits
        return readTail(at: url, maxBytes: limits.bytes, before: nil, quantum: limits.quantum)
    }

    /// How far back the usual read of a log's end goes (`tailByteLimit`), and the step its start
    /// moves in (`windowQuantum`); a test sets smaller ones.
    @TaskLocal static var endWindowOverride: (bytes: Int, quantum: Int)?
    static var endWindowLimits: (bytes: Int, quantum: Int) { endWindowOverride ?? (tailByteLimit, windowQuantum) }

    /// The start of the usual read's window moves in steps of this many bytes: between two steps
    /// a log that grows keeps its window's start, so only the appended lines need folding.
    static let windowQuantum = 1024 * 1024

    /// Where `readEndWindow` would start the window over these lines (each line's start and its
    /// length without images, the last maybe still being written): the first line at or after the
    /// step (`quantum`) at or before the line where they hold `bytes`. nil when they never do
    /// (the window is the whole log).
    static func windowStart(offsets: [Int], kept: [Int]) -> Int? {
        let limits = endWindowLimits
        var sum = 0
        var index = kept.count - 1
        while index >= 0 {
            sum += kept[index]
            if sum >= limits.bytes { break }
            index -= 1
        }
        guard index >= 0 else { return nil }
        let floor = (offsets[index] / limits.quantum) * limits.quantum
        var first = index
        while first > 0 && offsets[first - 1] >= floor { first -= 1 }
        return offsets[first]
    }

    /// Where `byte` occurs in `data`, counted from its start.
    static func positions(of byte: UInt8, in data: Data) -> [Int] {
        data.withUnsafeBytes { raw -> [Int] in
            guard let base = raw.baseAddress else { return [] }
            var found: [Int] = []
            var cursor = 0
            while cursor < raw.count, let hit = memchr(base + cursor, Int32(byte), raw.count - cursor) {
                let index = base.distance(to: UnsafeRawPointer(hit))
                found.append(index)
                cursor = index + 1
            }
            return found
        }
    }

    static let readChunkBytes = 1024 * 1024
    static let maxReadBytes = 64 * 1024 * 1024
    /// Shorter strings stay: they cannot crowd anything out.
    private static let inlineImageMinBytes = 4096

    /// The line with the base64 of every long inline image emptied: a JSON `"data":"…"` string
    /// (Claude Code's image blocks) and a data URL's payload after `;base64,`. The JSON stays
    /// valid; a string with an escape in it is not base64 and stays whole.
    ///
    /// Given where the line starts in its file, each payload is replaced by a marker naming where
    /// it is (`DeckTurnImages.LogMarker`), so a prompt's image can be read from the log when it
    /// is shown, without the transcript ever holding its base64.
    static func withoutInlineImages(_ line: Data, lineOffset: Int? = nil) -> Data {
        guard line.count > inlineImageMinBytes else { return line }
        return line.withUnsafeBytes { raw -> Data in
            guard let base = raw.baseAddress else { return line }
            let count = raw.count
            func find(_ marker: StaticString, from start: Int) -> Int? {
                guard start < count,
                      let hit = memmem(base + start, count - start, marker.utf8Start, marker.utf8CodeUnitCount) else { return nil }
                return base.distance(to: UnsafeRawPointer(hit))
            }
            var out = Data()
            var cursor = 0
            var dataAt = find(#""data":""#, from: 0)
            var urlAt = find(";base64,", from: 0)
            while true {
                let next: (at: Int, length: Int)
                switch (dataAt, urlAt) {
                case let (d?, u?): next = d < u ? (d, 8) : (u, 8)
                case let (d?, nil): next = (d, 8)
                case let (nil, u?): next = (u, 8)
                case (nil, nil): out.append(base.assumingMemoryBound(to: UInt8.self) + cursor, count: count - cursor); return out
                }
                let payloadStart = next.at + next.length
                let quote = memchr(base + payloadStart, 0x22, count - payloadStart).map { base.distance(to: UnsafeRawPointer($0)) } ?? count
                let length = quote - payloadStart
                let escaped = length > 0 && memchr(base + payloadStart, 0x5C, length) != nil
                out.append(base.assumingMemoryBound(to: UInt8.self) + cursor, count: payloadStart - cursor)
                let cut = length >= inlineImageMinBytes && !escaped
                if cut, let lineOffset, startsLikeImageBase64(base + payloadStart, length) {
                    out.append(contentsOf: Array(DeckTurnImages.LogMarker.make(offset: lineOffset + payloadStart, length: length).utf8))
                }
                cursor = cut ? quote : payloadStart
                if dataAt != nil && dataAt! < payloadStart { dataAt = find(#""data":""#, from: payloadStart) }
                if urlAt != nil && urlAt! < payloadStart { urlAt = find(";base64,", from: payloadStart) }
            }
        }
    }

    /// Base64 whose bytes start like a PNG, JPEG, GIF or WebP file: an image, not some other
    /// long string a log happens to keep under `"data"`.
    private static func startsLikeImageBase64(_ start: UnsafeRawPointer, _ length: Int) -> Bool {
        for magic in ["iVBORw0KGgo", "/9j/", "R0lGOD", "UklGR"] where length >= magic.utf8.count {
            if memcmp(start, magic, magic.utf8.count) == 0 { return true }
        }
        return false
    }

    /// The records a parser reads: the end of a log, or a page of earlier records.
    struct LogWindow {
        let records: [TailRecord]
        /// There are records before them.
        let truncated: Bool
        /// For a page: where the log is read back from (`DeckStructuredTranscript.earlier_offset`).
        let before: Int?
        /// A quick read's (`readingQuickly`): less of the log's end than the usual window.
        var quick = false

        /// What a page with no records, or none that make a turn, gives: nothing more for a log's
        /// end, and the records before it for a page.
        var emptyResult: DeckParsedLog? {
            guard before != nil else { return nil }
            return DeckParsedLog(turns: [], earlierOffset: truncated ? (records.first?.offset ?? before) : nil)
        }
    }

    /// The records a parse reads: a page before `before`, a quick read's end, or the usual
    /// window of the log's end (`readEndWindow`).
    static func readLogWindow(at url: URL, before: Int?) -> LogWindow {
        if before == nil, quickTailBytes == nil {
            let read = readEndWindow(at: url)
            return LogWindow(records: read.records, truncated: read.truncated, before: nil)
        }
        let read = readTailRecords(at: url, maxBytes: before == nil ? (quickTailBytes ?? tailByteLimit) : tailByteLimit, before: before)
        return LogWindow(records: read.records, truncated: read.truncated, before: before, quick: before == nil)
    }

    /// Notes where each turn the latest record made starts: the record's offset.
    static func stampLogOffsets(_ turns: inout [DeckTranscriptTurn], offset: Int) {
        var index = turns.count - 1
        while index >= 0, turns[index].logOffset == nil {
            turns[index].logOffset = offset
            index -= 1
        }
    }

    /// The turns a parser made of a window, as the reader returns them.
    ///
    /// A window that starts inside the file can start inside an assistant turn. That turn would be
    /// named after whichever line happens to come first, and change name as the window moves:
    /// it is the "head" turn (`isTruncatedHeadTurn`). A page's head is named after where the page
    /// starts, apart from the head of the log's end, which the conversation may still show. So is
    /// a quick read's: the usual read that follows it starts further back, often in another turn,
    /// and with one name for both that turn took over what the other had on screen (its height,
    /// the reader's place, what Select All takes).
    ///
    /// The log's end returns its latest `maxReturnedTurns` turns; a page all of its turns.
    static func finishedLog(_ parsed: [DeckTranscriptTurn], sideChat logged: DeckLoggedSideChat? = nil, prefix: String, window: LogWindow) -> DeckParsedLog? {
        var turns = parsed
        let sideChat = logged.map { chat in
            DeckSideChat(question: chat.question, answer: chat.answer, count: chat.count,
                         followed: turns.last { $0.kind == .user }?.logOffset.map { $0 > chat.offset } ?? false)
        }
        guard !turns.isEmpty else {
            var empty = window.emptyResult
            empty?.sideChat = sideChat
            return empty
        }
        if window.truncated, turns[0].kind == .assistant {
            let usual = window.before == nil && !window.quick
            turns[0].id = usual ? "\(prefix)-a-head" : "\(prefix)-a-head-\(window.records.first?.offset ?? 0)"
        }
        if window.before != nil {
            return DeckParsedLog(turns: turns, earlierOffset: window.truncated ? turns[0].logOffset : nil)
        }
        let kept = Array(turns.suffix(maxReturnedTurns))
        let more = window.truncated || kept.count < turns.count
        return DeckParsedLog(turns: kept, earlierOffset: more ? kept[0].logOffset : nil, sideChat: sideChat)
    }

    /// A turn the reader's window starts inside (`finishedLog`): only its end is read.
    public static func isTruncatedHeadTurn(_ id: String) -> Bool {
        id.hasSuffix("-a-head") || id.range(of: "-a-head-") != nil
    }

    // MARK: - Earlier records (加载更早的记录)

    /// The turns of the part of a local agent's log that ends at `before` (where the
    /// conversation shown starts, `DeckStructuredTranscript.earlier_offset`): about as much as
    /// the reader reads at the log's end, from where a line starts. Its `earlierOffset` is where
    /// to read back from next, nil once the log's start is read.
    ///
    /// Cursor's chat is read whole: every turn before the one at place `before`.
    /// nil for a source with no log of its own on this Mac.
    public static func earlierTurns(source: String, path: String, before: Int) -> DeckParsedLog? {
        guard !path.isEmpty, before >= 0 else { return nil }
        let url = URL(fileURLWithPath: path)
        switch source {
        case "track_a_claude": return parseClaudeLogUncached(at: url, before: before)
        case "track_a_codex": return parseCodexLogUncached(at: url, before: before)
        case "track_a_antigravity": return parseAntigravityLogUncached(at: url, before: before)
        case "track_a_cursor": return earlierCursorTurns(at: url, before: before)
        default: return nil
        }
    }

    static func truncate(_ s: String, maxChars: Int) -> String {
        // A string has no more characters than UTF-16 units, and a string from JSON (bridged)
        // knows that count at once: most tool outputs need no walk at all.
        if s.utf16.count <= maxChars { return s }
        // Walks at most `maxChars` characters. Counting the whole string first made every large
        // tool result (tens of kilobytes each) cost a full pass, on every parse of the log.
        let head = s.prefix(maxChars)
        guard head.endIndex != s.endIndex else { return s }
        return String(head) + "…"
    }

    /// The longest message (an answer, a prompt) shown whole. Answers of 6,000-odd characters
    /// are common (a review, a report); cut at 6,000 they ended mid-sentence on a bare "…" that
    /// read as part of the text.
    static let messageTextLimit = 60_000

    private static let cutNoticeStart = "\n\n…（消息太长"

    /// A message as shown: whole, or cut after `messageTextLimit` characters with a line that
    /// says so, never a bare "…" that reads as the message's own end.
    static func truncateMessage(_ s: String) -> String {
        if s.utf16.count <= messageTextLimit { return s }
        // Already cut (an answer's text, cut as a step, then as the turn's): keep its count.
        if let kept = keptHead(ofCutMessage: s), kept.count <= messageTextLimit { return s }
        let head = s.prefix(messageTextLimit)
        guard head.endIndex != s.endIndex else { return s }
        return String(head) + "\(cutNoticeStart)，这里只显示了前 \(messageTextLimit) 字，共 \(s.count) 字）"
    }

    /// What `truncateMessage` kept of a message it cut; nil for a message shown whole.
    static func keptHead(ofCutMessage text: String) -> String? {
        guard text.hasSuffix("字）"), let notice = text.range(of: cutNoticeStart, options: .backwards) else { return nil }
        return String(text[..<notice.lowerBound])
    }
}

/// The turns read from an agent's log, and where they start in it when the log has more before
/// them (`DeckStructuredTranscript.earlier_offset`).
public struct DeckParsedLog: Equatable, Sendable {
    public var turns: [DeckTranscriptTurn]
    /// Where the first of `turns` starts in the log, when there is more before it (records not
    /// read, or turns left out); nil when they start at the log's start.
    public var earlierOffset: Int?
    /// The latest exchange of Claude Code's side chat (`/btw`), read at the log's end only.
    public var sideChat: DeckSideChat?

    public init(turns: [DeckTranscriptTurn], earlierOffset: Int?, sideChat: DeckSideChat? = nil) {
        self.turns = turns
        self.earlierOffset = earlierOffset
        self.sideChat = sideChat
    }
}

/// Remembers the turns parsed from a log file together with the file's identity on disk
/// (inode, size, modification time), and hands them back while that identity is unchanged.
final class DeckParsedTranscriptCache: @unchecked Sendable {
    private struct Entry {
        let stamp: String
        let log: DeckParsedLog?
        var lastUsed: UInt64
    }

    private static let maxEntries = 24
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    private static func stamp(of url: URL) -> String {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return "-" }
        return "\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    func log(parser: String, files: [URL], parse: () -> DeckParsedLog?) -> DeckParsedLog? {
        // A quick read of the end only is used once, before the usual read: not kept, and not
        // served the usual read's result either.
        if DeckLocalTrackAReader.quickTailBytes != nil { return parse() }
        let key = parser + "|" + files.map(\.path).joined(separator: "|")
        // Taken before reading: content appended during the parse changes the stamp again, so the
        // next call parses once more instead of keeping a stale result.
        let stamp = files.map(Self.stamp(of:)).joined(separator: "|")

        lock.lock()
        clock &+= 1
        if var hit = entries[key], hit.stamp == stamp {
            hit.lastUsed = clock
            entries[key] = hit
            lock.unlock()
            return hit.log
        }
        lock.unlock()

        let parsed = parse()

        lock.lock()
        clock &+= 1
        entries[key] = Entry(stamp: stamp, log: parsed, lastUsed: clock)
        if entries.count > Self.maxEntries,
           let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            entries.removeValue(forKey: oldest)
        }
        lock.unlock()
        return parsed
    }
}

/// Generic cache keyed by `(parser, file path)` and invalidated immediately whenever the file's
/// `(inode, size, mtime)` changes on disk.
final class DeckFileStampCache<Value>: @unchecked Sendable {
    private struct Entry {
        let stamp: String
        let value: Value
        var lastUsed: UInt64
    }

    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(maxEntries: Int = 32) {
        self.maxEntries = maxEntries
    }

    private static func stamp(of url: URL) -> String {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return "-" }
        return "\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    func value(parser: String, url: URL, compute: () -> Value) -> Value {
        let key = parser + "|" + url.path
        let stamp = Self.stamp(of: url)

        lock.lock()
        clock &+= 1
        if var hit = entries[key], hit.stamp == stamp {
            hit.lastUsed = clock
            entries[key] = hit
            lock.unlock()
            return hit.value
        }
        lock.unlock()

        let computed = compute()

        lock.lock()
        clock &+= 1
        entries[key] = Entry(stamp: stamp, value: computed, lastUsed: clock)
        if entries.count > maxEntries,
           let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            entries.removeValue(forKey: oldest)
        }
        lock.unlock()
        return computed
    }
}

/// Short-TTL cache for `locateAgentSessionHint(block:)` keyed by `(pid, target)` so periodic
/// background polls avoid running `proc_listpids` + `proc_pidfdinfo` across every descendant FD.
final class DeckSessionHintCache: @unchecked Sendable {
    private struct Entry {
        let hint: DeckAgentSessionHint?
        let expiresAt: UInt64
        var lastUsed: UInt64
    }

    private let ttlNanos: UInt64
    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(ttl: TimeInterval, maxEntries: Int = 64) {
        self.ttlNanos = UInt64(max(0.1, ttl) * 1_000_000_000)
        self.maxEntries = maxEntries
    }

    func value(pid: Int32, target: String, compute: () -> DeckAgentSessionHint?) -> DeckAgentSessionHint? {
        let key = "\(pid)|\(target)"
        let now = DispatchTime.now().uptimeNanoseconds

        lock.lock()
        clock &+= 1
        if var hit = entries[key], now < hit.expiresAt {
            hit.lastUsed = clock
            entries[key] = hit
            lock.unlock()
            return hit.hint
        }
        lock.unlock()

        let computed = compute()
        // Never cache negative (`nil`) hits: a freshly spawned agent or `/clear` opens its lock
        // file milliseconds later and must be picked up on the very next poll.
        guard let computed else { return nil }

        lock.lock()
        clock &+= 1
        entries[key] = Entry(hint: computed, expiresAt: now &+ ttlNanos, lastUsed: clock)
        if entries.count > maxEntries,
           let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            entries.removeValue(forKey: oldest)
        }
        lock.unlock()
        return computed
    }
}

/// Cache for `findFileContaining(in:needle:suffix:)` verified by a cheap `access(F_OK)` on hit.
final class DeckFileLookupCache: @unchecked Sendable {
    private struct Entry {
        let url: URL
        var lastUsed: UInt64
    }

    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(maxEntries: Int = 128) {
        self.maxEntries = maxEntries
    }

    func lookup(root: URL, needle: String, suffix: String, scan: () -> URL?) -> URL? {
        let key = "\(root.path)|\(needle)|\(suffix)"
        lock.lock()
        clock &+= 1
        if var hit = entries[key] {
            if access(hit.url.path, F_OK) == 0 {
                hit.lastUsed = clock
                entries[key] = hit
                lock.unlock()
                return hit.url
            }
            entries.removeValue(forKey: key)
        }
        lock.unlock()

        guard let found = scan() else { return nil }

        lock.lock()
        clock &+= 1
        entries[key] = Entry(url: found, lastUsed: clock)
        if entries.count > maxEntries,
           let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            entries.removeValue(forKey: oldest)
        }
        lock.unlock()
        return found
    }
}

// MARK: - The parsers as folds (`DeckLogFold`)

extension DeckLocalTrackAReader {
    /// Claude Code's side chat (`/btw`, 2.1.354): a `system` record with no text of its own, whose
    /// `pluginRow` holds every question asked in it so far with its answer (Markdown). The last
    /// one, nil for any other record. Same rule as the server's `claude_side_chat` (`deck_log.rs`).
    static func claudeSideChat(_ record: [String: Any], offset: Int) -> DeckLoggedSideChat? {
        guard let row = record["pluginRow"] as? [String: Any], (row["plugin"] as? String) == "cc-plugin-btw",
              let data = row["data"] as? [String: Any], (data["key"] as? String) == "chat",
              let exchanges = data["value"] as? [[String: Any]], let last = exchanges.last,
              let question = (last["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty else { return nil }
        let answer = ((last["answer"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return DeckLoggedSideChat(question: truncateMessage(question), answer: truncateMessage(answer), count: exchanges.count, offset: offset)
    }

    /// Claude Code's log (`parseClaudeLog`) as a fold (`DeckLogFold`).
    struct ClaudeLogFold: DeckLogFold {
        let url: URL
        let sideChain: Bool
        /// Subagents' logs sit in the session's folder, also for a subagent's own subagents.
        let sessionDir: URL

        init(url: URL, sideChain: Bool) {
            self.url = url
            self.sideChain = sideChain
            sessionDir = url.deletingLastPathComponent().lastPathComponent == "subagents"
                ? url.deletingLastPathComponent().deletingLastPathComponent()
                : url.deletingPathExtension()
        }

        var prefix: String { "claude" }

        struct State: DeckLogFoldState {
            var turns: [DeckTranscriptTurn] = []
            /// Set after a hidden `/model` or `/effort`, so what it printed is dropped too.
            var skipNextCommandOutput = false
            /// A slash command with arguments just logged, as its turn and its full text: if Claude Code
            /// expands it into a prompt (a skill or custom command, logged next as a meta message),
            /// the user wrote a message that starts with a command, and it is shown as theirs.
            var promptCommand: (index: Int, text: String)?
            var sideChat: DeckLoggedSideChat?
        }

        /// The records' rewind branches (`claudeAbandonedRecordIDs`).
        struct Facts {
            var graph = ClaudeBranchGraph()
            var abandoned: Set<String> = []
        }

        func initialState() -> State { State() }
        func initialFacts() -> Facts { Facts() }
        func parse(_ record: TailRecord) -> [String: Any]? { claudeRecord(record.line) }
        func gather(_ object: [String: Any], offset: Int, into facts: inout Facts) { facts.graph.add(object, offset: offset) }
        func settle(_ facts: inout Facts) { facts.abandoned = facts.graph.abandoned() }

        /// A rewind (or a record that ends one) changes which records are left out.
        func firstAffected(old: Facts, new: Facts, state: State, foldedBefore: Int) -> Int? {
            guard old.abandoned != new.abandoned else { return nil }
            var first: Int?
            for id in old.abandoned.symmetricDifference(new.abandoned) {
                guard let offset = new.graph.offset(of: id), offset < foldedBefore else { continue }
                first = min(first ?? offset, offset)
            }
            return first
        }

        func fold(_ object: [String: Any]?, offset: Int, facts: Facts, into state: inout State) {
            func attachToolOutput(toolUseID: String, output: String, isError: Bool, result: [String: Any]?) {
                let trimmedOut = output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !toolUseID.isEmpty,
                      let lastIdx = state.turns.indices.last, state.turns[lastIdx].kind == .assistant else {
                    return
                }
                let clipped = trimmedOut.isEmpty ? nil : truncate(trimmedOut, maxChars: 2400)
                for sIdx in state.turns[lastIdx].steps.indices {
                    if state.turns[lastIdx].steps[sIdx].kind == .tool && state.turns[lastIdx].steps[sIdx].itemID == toolUseID,
                       var tool = state.turns[lastIdx].steps[sIdx].tool {
                        if let clipped { tool.output = clipped }
                        if isError {
                            tool.isError = true
                            // A failed Bash call's result starts "Exit code N".
                            if trimmedOut.hasPrefix("Exit code "),
                               let code = Int(trimmedOut.dropFirst(10).prefix { $0.isNumber || $0 == "-" }) {
                                tool.exitCode = code
                            }
                        }
                        if let result { DeckClaudeTools.applyResult(result, to: &tool) }
                        if let agentID = result?["agentId"] as? String, !agentID.isEmpty,
                           !agentID.contains("/"), !agentID.contains("..") {
                            tool.subagentLog = sessionDir.appendingPathComponent("subagents/agent-\(agentID).jsonl").path
                        }
                        state.turns[lastIdx].steps[sIdx].tool = tool
                    }
                }
                if let clipped, let tIdx = state.turns[lastIdx].tools.lastIndex(where: { _ in
                    state.turns[lastIdx].steps.contains(where: { $0.itemID == toolUseID })
                }) {
                    state.turns[lastIdx].tools[tIdx].output = clipped
                }
            }

            // Ids count up from the line's position in the file, not from the top of the window.
            var seq = offset
            guard let obj = object, let kind = obj["type"] as? String else {
                return
            }
            if kind == "system", let chat = claudeSideChat(obj, offset: offset) {
                state.sideChat = chat
                return
            }
            if !sideChain && (obj["isSidechain"] as? Bool) == true {
                return
            }
            if let uuid = obj["uuid"] as? String, facts.abandoned.contains(uuid) {
                return
            }
            if (obj["isMeta"] as? Bool) == true {
                if kind == "user", let command = state.promptCommand, command.index == state.turns.indices.last,
                   isClaudeCommandExpansion(obj["message"]) {
                    state.turns[command.index].kind = .user
                    state.turns[command.index].text = truncateMessage(command.text)
                }
                state.promptCommand = nil
                return
            }
            if kind == "user" || kind == "assistant" {
                state.promptCommand = nil
            }
            // After compacting its context Claude Code stores the summary as a user message. It is
            // the agent's own bookkeeping, not something the user said: the conversation simply goes on.
            if (obj["isCompactSummary"] as? Bool) == true {
                return
            }
            if kind == "system" {
                if let notice = claudeSafeguardNotice(obj) {
                    seq += 1
                    state.turns.append(DeckTranscriptTurn(id: "claude-sys-\(seq)", kind: notice.kind, text: truncate(notice.text, maxChars: 1200)))
                }
                return
            }

            // A prompt sent while Claude was working is handed to it at its next tool call, and
            // logged only as this attachment, never as a user message. It is the user's message,
            // where it was taken up (and no longer one Deck shows as waiting).
            if kind == "attachment" {
                if let text = claudeInjectedPrompt(obj["attachment"]) {
                    let blocks = ((obj["attachment"] as? [String: Any])?["prompt"] as? [[String: Any]]) ?? []
                    state.turns.append(DeckTranscriptTurn(id: "claude-u-\(seq)", kind: .user, text: truncateMessage(text),
                                                    images: claudeImages(in: blocks, logPath: url.path)))
                } else if let a = obj["attachment"] as? [String: Any], (a["type"] as? String) == "queued_command",
                          let note = (a["prompt"] as? String).flatMap(DeckClaudeTaskNotification.init) {
                    note.apply(to: &state.turns)
                }
                return
            }


            if kind == "user" {
                guard let msg = obj["message"] as? [String: Any] else { return }
                var sawToolResult = false
                if let arr = msg["content"] as? [[String: Any]] {
                    for item in arr where (item["type"] as? String) == "tool_result" {
                        sawToolResult = true
                        if let tid = item["tool_use_id"] as? String {
                            let resText = extractClaudeToolResultText(item["content"])
                                .replacingOccurrences(of: "<persisted-output>", with: "")
                                .replacingOccurrences(of: "</persisted-output>", with: "")
                            attachToolOutput(
                                toolUseID: tid,
                                output: resText,
                                isError: (item["is_error"] as? Bool) == true,
                                result: obj["toolUseResult"] as? [String: Any]
                            )
                        }
                    }
                }
                if sawToolResult || obj["toolUseResult"] != nil {
                    return
                }

                var userText = ""
                var images: [DeckTurnImage] = []
                if let str = msg["content"] as? String {
                    userText = str
                } else if let arr = msg["content"] as? [[String: Any]] {
                    let texts = arr.compactMap { item -> String? in
                        guard (item["type"] as? String) == "text" else { return nil }
                        return item["text"] as? String
                    }
                    let hasImage = arr.contains { ($0["type"] as? String) == "image" }
                    images = hasImage ? claudeImages(in: arr, logPath: url.path) : []
                    // A pasted image is named in the text ("[Image #1]"); one sent alone is not.
                    // Either way the bubble shows the image itself once it could be read.
                    userText = texts.joined(separator: "\n")
                    if hasImage && images.isEmpty && !userText.contains("[Image") {
                        userText = userText.isEmpty ? "[图片]" : userText + "\n[图片]"
                    }
                }

                // A background command or subagent finished: its result belongs to the call
                // that started it, not to a message from the user.
                if let note = DeckClaudeTaskNotification(userText) {
                    note.apply(to: &state.turns)
                    return
                }
                if userText.hasPrefix("[Request interrupted by user") {
                    state.turns.append(DeckTranscriptTurn(id: "claude-n-\(seq)", kind: .notice, text: "已中断"))
                    return
                }

                // Slash commands: Claude Code logs the command, then what it printed. Shown as a
                // command with its result; dropped, a command sent from Deck seemed to do nothing.
                if let command = claudeSlashCommand(userText) {
                    // `/clear` is where this conversation starts, not a part of it.
                    guard command != "/clear" else { return }
                    // Model and effort are settings: Deck's picker shows them and sends these
                    // commands itself. Neither they nor what they print belong in the conversation.
                    if isClaudeSettingCommand(command) {
                        state.skipNextCommandOutput = true
                        return
                    }
                    state.skipNextCommandOutput = false
                    seq += 1
                    state.turns.append(DeckTranscriptTurn(id: "claude-c-\(seq)", kind: .command, text: truncate(command, maxChars: 400)))
                    if command.contains(" ") {
                        state.promptCommand = (state.turns.count - 1, command)
                    }
                    return
                }
                if let printed = claudeLocalCommandOutput(userText) {
                    if state.skipNextCommandOutput {
                        state.skipNextCommandOutput = false
                        return
                    }
                    if let last = state.turns.indices.last, state.turns[last].kind == .command, state.turns[last].output == nil, !printed.isEmpty {
                        state.turns[last].output = truncate(printed, maxChars: 1200)
                    }
                    return
                }

                let cleaned = cleanClaudeUserText(userText)
                guard !cleaned.isEmpty || !images.isEmpty, !isClaudeCompactionSummary(cleaned) else { return }
                seq += 1
                state.turns.append(
                    DeckTranscriptTurn(
                        id: "claude-u-\(seq)",
                        kind: .user,
                        text: truncateMessage(cleaned),
                        images: images
                    )
                )
            } else if kind == "assistant" {
                guard let msg = obj["message"] as? [String: Any],
                      let content = msg["content"] as? [[String: Any]] else {
                    return
                }
                // Claude Code logs a failed request (usage limit, overload, network) as an
                // assistant message; it is an error, not an answer.
                if (obj["isApiErrorMessage"] as? Bool) == true {
                    let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        seq += 1
                        state.turns.append(DeckTranscriptTurn(id: "claude-err-\(seq)", kind: .system, text: truncate(text, maxChars: 1200)))
                    }
                    return
                }
                var newSteps: [DeckTimelineStep] = []

                for item in content {
                    switch item["type"] as? String {
                    case "thinking":
                        if let t = item["thinking"] as? String {
                            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                            if DeckLocalTrackAReader.isClaudeInterimNote(t) {
                                // A remark to the reader between tool calls: text, which the merge
                                // below shows as commentary before the calls that follow it.
                                seq += 1
                                newSteps.append(DeckTimelineStep(
                                    id: "claude-step-\(seq)",
                                    kind: .text,
                                    text: truncateMessage(trimmed)
                                ))
                            } else if !trimmed.isEmpty {
                                seq += 1
                                newSteps.append(DeckTimelineStep(
                                    id: "claude-step-\(seq)",
                                    kind: .thinking,
                                    text: truncate(trimmed, maxChars: 2400)
                                ))
                            }
                        }
                    case "tool_use":
                        let name = (item["name"] as? String) ?? "tool"
                        let tool = DeckClaudeTools.summary(name: name, input: item["input"] as? [String: Any], cwd: obj["cwd"] as? String)
                        let toolID = item["id"] as? String
                        seq += 1
                        newSteps.append(DeckTimelineStep(
                            id: "claude-step-\(seq)",
                            kind: .tool,
                            tool: tool,
                            itemID: toolID
                        ))
                    case "text":
                        if let t = item["text"] as? String {
                            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                seq += 1
                                newSteps.append(DeckTimelineStep(
                                    id: "claude-step-\(seq)",
                                    kind: .text,
                                    text: truncateMessage(trimmed)
                                ))
                            }
                        }
                    default:
                        break
                    }
                }

                guard !newSteps.isEmpty else { return }
                appendOrMergeAssistantSteps(newSteps, prefix: "claude", seq: &seq, into: &state.turns)
                // Claude Code writes "<synthetic>" on messages it made up itself.
                if let model = msg["model"] as? String, model.hasPrefix("claude"),
                   let last = state.turns.indices.last, state.turns[last].kind == .assistant {
                    state.turns[last].model = model
                    if let effort = obj["effort"] as? String, !effort.isEmpty { state.turns[last].effort = effort }
                }
            }
        }
    }

    /// A Codex (or TRAE) rollout (`parseCodexLog`) as a fold (`DeckLogFold`).
    struct CodexLogFold: DeckLogFold {
        let url: URL
        var urlPath: String { url.path }
        var prefix: String { "codex" }

        struct State: DeckLogFoldState {
            var turns: [DeckTranscriptTurn] = []
            var seenCallIDs = Set<String>()
            /// The model and effort each turn ran with: Codex writes a `turn_context` record when a
            /// turn starts (`/model` in the terminal changes the next one). Every turn read after it
            /// carries it, so the conversation's latest turn tells what the tab runs now.
            var context: (model: String, effort: String?)?
            var stamped = 0
            /// The images of the user's latest message as the model was given them (data URLs, in the
            /// `response_item` written just before the message's own record, which names only the
            /// pasted file's path, often deleted by now).
            var latestInputImages: (turnID: String?, images: [DeckTurnImage])?
            /// The function calls shown as steps, by call id: where each was logged (an item
            /// reporting one later hides it, `firstAffected`).
            var shownCalls: [String: Int] = [:]
            /// Where the first record folded starts.
            var firstOffset: Int?

            mutating func stampTurns() {
                while stamped < turns.count {
                    if let context, turns[stamped].model == nil {
                        turns[stamped].model = context.model
                        turns[stamped].effort = context.effort
                    }
                    stamped += 1
                }
            }
        }

        /// Whether the rollout reports items (`item_completed`), and the ids of every item: a
        /// function call one of them reports (directly, or as the code-mode script that ran it:
        /// `code-mode-nested:N:<call id>:exec-…`) is not shown a second time.
        struct Facts {
            var usesItemEvents = false
            var itemIDs = Set<String>()
        }

        func initialState() -> State { State() }
        func initialFacts() -> Facts { Facts() }

        func parse(_ record: TailRecord) -> [String: Any]? {
            guard let data = record.line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }

        func gather(_ object: [String: Any], offset: Int, into facts: inout Facts) {
            let payload = object["payload"] as? [String: Any]
            if (object["type"] as? String) == "event_msg", (payload?["type"] as? String) == "item_completed" {
                facts.usesItemEvents = true
            }
            guard let item = payload?["item"] as? [String: Any], let id = item["id"] as? String else { return }
            facts.itemIDs.insert(id)
            for part in id.split(separator: ":") where part.hasPrefix("call_") { facts.itemIDs.insert(String(part)) }
            if let callID = item["call_id"] as? String { facts.itemIDs.insert(callID) }
        }

        /// Items reporting a call already shown hide it; a rollout found to report items reads
        /// its user messages, answers and scripts differently from its start.
        func firstAffected(old: Facts, new: Facts, state: State, foldedBefore: Int) -> Int? {
            if old.usesItemEvents != new.usesItemEvents { return state.firstOffset }
            guard new.usesItemEvents, new.itemIDs.count != old.itemIDs.count, !state.shownCalls.isEmpty else { return nil }
            var first: Int?
            for id in new.itemIDs.subtracting(old.itemIDs) {
                guard let offset = state.shownCalls[id], offset < foldedBefore else { continue }
                first = min(first ?? offset, offset)
            }
            return first
        }

        func finish(_ state: inout State) {
            state.stampTurns()
        }

        func fold(_ object: [String: Any]?, offset: Int, facts: Facts, into state: inout State) {
            func attachCodexToolOutput(callID: String?, output: String) {
                guard let callID, !callID.isEmpty else { return }
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let lastIdx = state.turns.indices.last, state.turns[lastIdx].kind == .assistant else {
                    return
                }
                let clipped = truncate(trimmed, maxChars: 2400)
                for sIdx in state.turns[lastIdx].steps.indices where state.turns[lastIdx].steps[sIdx].itemID == callID {
                    // An async question's `{"accepted":true}` is no answer: its row keeps the questions.
                    guard state.turns[lastIdx].steps[sIdx].tool?.name != DeckCodexAsyncQuestion.toolName else { continue }
                    state.turns[lastIdx].steps[sIdx].tool?.output = clipped
                }
            }
            // Codex's async question (`request_user_input_async`): Claude Code's AskUserQuestion row.
            func appendAsyncQuestion(_ questions: [DeckCodexAsyncQuestion.Question], itemID: String?, seq: inout Int) {
                seq += 1
                appendOrMergeAssistantSteps([
                    DeckTimelineStep(id: "codex-step-\(seq)", kind: .tool, tool: DeckCodexAsyncQuestion.toolSummary(questions), itemID: itemID)
                ], prefix: "codex", seq: &seq, into: &state.turns)
            }
            // A user message: a reply to async questions marks their rows answered and reads as
            // its answers; any other text is the user's prompt.
            func appendUserTurn(_ msg: String, images: [DeckTurnImage], seq: inout Int) {
                var text = msg
                if let answers = DeckCodexAsyncQuestion.parseReply(msg) {
                    for tIdx in state.turns.indices.reversed() {
                        for sIdx in state.turns[tIdx].steps.indices {
                            guard let id = state.turns[tIdx].steps[sIdx].itemID, state.turns[tIdx].steps[sIdx].tool != nil else { continue }
                            let mine = answers.filter { $0.callID == id }.map(\.answer)
                            if !mine.isEmpty { state.turns[tIdx].steps[sIdx].tool?.resultSummary = mine.joined(separator: "、") }
                        }
                    }
                    text = DeckCodexAsyncQuestion.replySummary(answers)
                }
                guard !text.isEmpty || !images.isEmpty else { return }
                seq += 1
                state.turns.append(DeckTranscriptTurn(id: "codex-u-\(seq)", kind: .user, text: truncateMessage(text), images: images))
            }

            guard let obj = object else { return }
            if state.firstOffset == nil { state.firstOffset = offset }
            state.stampTurns()
            var seq = offset
            let recordType = (obj["type"] as? String) ?? ""
            let payload = (obj["payload"] as? [String: Any]) ?? obj
            let ptype = (payload["type"] as? String) ?? ""

            if recordType == "response_item", ptype == "message", (payload["role"] as? String) == "user",
               let content = payload["content"] as? [[String: Any]],
               content.contains(where: { ($0["type"] as? String) == "input_image" }) {
                let images = content.compactMap { part -> DeckTurnImage? in
                    guard (part["type"] as? String) == "input_image", let dataURL = part["image_url"] as? String else { return nil }
                    return DeckTurnImages.shared.image(dataURL: dataURL, logPath: urlPath)
                }
                let meta = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
                state.latestInputImages = (meta?["turn_id"] as? String, images)
            }

            if recordType == "turn_context" {
                if let model = (payload["model"] as? String)?.trimmingCharacters(in: .whitespaces), !model.isEmpty {
                    let effort = ((payload["effort"] as? String) ?? (payload["reasoning_effort"] as? String))?
                        .trimmingCharacters(in: .whitespaces)
                    state.context = (model, (effort?.isEmpty ?? true) ? nil : effort)
                }
                return
            }

            if ptype == "item_completed", let item = payload["item"] as? [String: Any] {
                let itemType = (item["type"] as? String) ?? ""
                let itemID = item["id"] as? String

                switch itemType {
                case "UserMessage":
                    let msg = extractCodexJoinedText(item["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let parts = (item["content"] as? [[String: Any]]) ?? []
                    let images = codexUserImages(parts: parts, dataURLs: [], localPaths: [],
                                                 turnID: payload["turn_id"] as? String,
                                                 latestInput: &state.latestInputImages, logPath: urlPath)
                    appendUserTurn(msg, images: images, seq: &seq)

                case "Reasoning":
                    let parts = [
                        extractCodexJoinedText(item["summary_text"]),
                        extractCodexJoinedText(item["summary"]),
                        extractCodexJoinedText(item["raw_content"]),
                        extractCodexJoinedText(item["content"])
                    ].filter { !$0.isEmpty }
                    let combined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !combined.isEmpty else { return }
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .thinking,
                            text: truncate(combined, maxChars: 2400),
                            itemID: itemID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "CommandExecution":
                    let cmd = codexCommandText(item["command"])
                    let output = ((item["aggregated_output"] as? String) ?? (item["formatted_output"] as? String))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let backgrounded = (item["status"] as? String) == "backgrounded"
                    let exitCode = backgrounded ? nil : codexInt(item["exit_code"])
                    let dur = codexDurationMs(item)
                    if let callID = item["call_id"] as? String { state.seenCallIDs.insert(callID) }
                    var tool = DeckToolSummary(
                        name: "Bash",
                        detail: cmd,
                        output: (output?.isEmpty ?? true) ? nil : truncate(output!, maxChars: 2400),
                        exitCode: exitCode,
                        durationMs: dur
                    )
                    if backgrounded { tool.resultSummary = "后台运行" }
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(id: "codex-step-\(seq)", kind: .tool, tool: tool, itemID: itemID)
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "ImageView":
                    let path = (item["path"] as? String) ?? ""
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(id: "codex-step-\(seq)", kind: .tool,
                                         tool: DeckToolSummary(name: "ImageView", detail: path), itemID: itemID)
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "Sleep":
                    let ms = codexInt(item["duration_ms"]) ?? 0
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(id: "codex-step-\(seq)", kind: .tool,
                                         tool: DeckToolSummary(name: "Sleep", detail: "\(ms / 1000)s"), itemID: itemID)
                    ], prefix: "codex", seq: &seq, into: &state.turns)


                case "FileChange":
                    let changes = DeckToolFileChange.codexChanges(item["changes"])
                    let paths = changes.map(\.path)
                    let detail = paths.isEmpty ? "修改文件" : paths.joined(separator: ", ")
                    let status = (item["status"] as? String) ?? ""
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .tool,
                            tool: DeckToolSummary(
                                name: "Edit",
                                detail: detail,
                                filePaths: paths.isEmpty ? nil : paths,
                                fileChanges: changes.isEmpty ? nil : changes,
                                isError: (status == "failed" || status == "declined") ? true : nil
                            ),
                            itemID: itemID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "McpToolCall":
                    let server = (item["server"] as? String) ?? ""
                    let toolName = (item["tool"] as? String) ?? ""
                    if toolName == "update_running_summary" { return }
                    let fullName = [server, toolName].filter { !$0.isEmpty }.joined(separator: ".")
                    let argsDetail = summarizeDictionaryInput(item["arguments"] as? [String: Any])
                    var tool = DeckToolSummary(name: fullName.isEmpty ? "MCP" : fullName, detail: argsDetail)
                    tool.output = codexMcpResultText(item["result"] ?? item["error"]).map { truncate($0, maxChars: 2400) }
                    if (item["status"] as? String) == "failed" { tool.isError = true }
                    tool.durationMs = codexDurationMs(item)
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(id: "codex-step-\(seq)", kind: .tool, tool: tool, itemID: itemID)
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "WebSearch":
                    let q = (item["query"] as? String) ?? ""
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .tool,
                            tool: DeckToolSummary(name: "WebSearch", detail: q),
                            itemID: itemID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "Extension":
                    let kindName = (item["kind"] as? String) ?? "Extension"
                    let action = item["action"] as? [String: Any]
                    var name = kindName
                    var detail = (item["query"] as? String) ?? (action?["query"] as? String) ?? ""
                    switch (kindName, action?["type"] as? String) {
                    case ("web.search", "openPage"):
                        name = "WebFetch"
                        detail = (action?["url"] as? String) ?? detail
                    case ("web.search", "findInPage"):
                        name = "WebFetch"
                        detail = [(action?["pattern"] as? String).map { "“\($0)”" }, action?["url"] as? String]
                            .compactMap { $0 }.joined(separator: " · ")
                    case ("web.search", _):
                        name = "WebSearch"
                    case ("clock.sleep", _):
                        name = "Sleep"
                        detail = "\((codexInt(item["durationMs"]) ?? 0) / 1000)s"
                    case ("image_gen.generation", _):
                        name = "ImageGen"
                        detail = (item["savedPath"] as? String) ?? (item["revisedPrompt"] as? String) ?? ""
                    default:
                        break
                    }
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .tool,
                            tool: DeckToolSummary(name: name, detail: truncate(detail, maxChars: 300)),
                            itemID: itemID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                case "AgentMessage":
                    let asked = DeckCodexAsyncQuestion.questions(ofItem: item)
                    if !asked.isEmpty {
                        appendAsyncQuestion(asked, itemID: itemID, seq: &seq)
                        return
                    }
                    let msg = extractCodexJoinedText(item["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !msg.isEmpty else { return }
                    let phase = (item["phase"] as? String)?.lowercased() ?? ""
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: phase == "commentary" ? .commentary : .text,
                            text: truncateMessage(msg),
                            itemID: itemID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)

                default:
                    break
                }
                return
            }

            // Legacy / supplementary `event_msg` & `response_item`
            if !facts.usesItemEvents && ptype == "user_message" {
                if let msg = payload["message"] as? String {
                    let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                    let images = codexUserImages(parts: [], dataURLs: (payload["images"] as? [String]) ?? [],
                                                 localPaths: (payload["local_images"] as? [String]) ?? [],
                                                 turnID: nil, latestInput: &state.latestInputImages, logPath: urlPath)
                    appendUserTurn(trimmed, images: images, seq: &seq)
                }
            } else if ptype == "agent_reasoning" || (recordType == "response_item" && ptype == "reasoning") {
                let rawSum = extractCodexJoinedText(payload["summary"])
                let rawText = (payload["text"] as? String) ?? extractCodexJoinedText(payload["content"])
                let combined = [rawSum, rawText].filter { !$0.isEmpty }.joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !combined.isEmpty {
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .thinking,
                            text: truncate(combined, maxChars: 2400)
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)
                }
            } else if recordType == "event_msg", ptype == "task_complete" || ptype == "error",
                      let message = DeckAppServerClient.turnErrorText(ptype == "error" ? payload : payload["error"]) {
                // A turn that failed: `task_complete` with `error {message, codex_error_info}`
                // (Codex 0.174: "You’ve hit your usage limit. … try again at 4:45 PM."), or an
                // `error` event (older Codex).
                seq += 1
                let turnID = (payload["turn_id"] as? String) ?? "\(seq)"
                state.turns.append(DeckTranscriptTurn(id: "codex-err-\(turnID)", kind: .system, text: truncate(message, maxChars: 1200)))
            } else if ptype == "turn_aborted" {
                seq += 1
                state.turns.append(DeckTranscriptTurn(id: "codex-n-\(seq)", kind: .notice, text: "已中断"))
            } else if ptype == "function_call" || ptype == "custom_tool_call" {
                let callID = payload["call_id"] as? String
                if let callID, !callID.isEmpty, !state.seenCallIDs.insert(callID).inserted {
                    return
                }
                // Already shown from its items: the code-mode script (`exec`) that made the
                // calls, and calls the items report themselves.
                if facts.usesItemEvents && ((payload["name"] as? String) == "exec" || callID.map(facts.itemIDs.contains) == true) {
                    return
                }
                if let name = payload["name"] as? String {
                    if let callID { state.shownCalls[callID] = offset }
                    let rawDetail = (payload["arguments"] as? String) ?? (payload["input"] as? String) ?? ""
                    if name == DeckCodexAsyncQuestion.askTool {
                        let asked = DeckCodexAsyncQuestion.questions(arguments: rawDetail)
                        if !asked.isEmpty {
                            appendAsyncQuestion(asked, itemID: callID, seq: &seq)
                            return
                        }
                    }
                    if name == DeckCodexAsyncQuestion.messageTool, let message = DeckCodexAsyncQuestion.message(arguments: rawDetail) {
                        seq += 1
                        appendOrMergeAssistantSteps([
                            DeckTimelineStep(id: "codex-step-\(seq)", kind: .text, text: truncateMessage(message), itemID: callID)
                        ], prefix: "codex", seq: &seq, into: &state.turns)
                        return
                    }
                    let cleanName = (name == "shell" || name == "exec_command" || name == "container.exec") ? "Bash" : name
                    var detail = truncate(rawDetail.trimmingCharacters(in: .whitespacesAndNewlines), maxChars: 140)
                    if let d = rawDetail.data(using: .utf8),
                       let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        let cmd = codexCommandText(args["command"] ?? args["cmd"])
                        if !cmd.isEmpty {
                            detail = truncate(cmd, maxChars: 140)
                        } else {
                            let s = summarizeDictionaryInput(args)
                            if !s.isEmpty { detail = s }
                        }
                    }
                    seq += 1
                    appendOrMergeAssistantSteps([
                        DeckTimelineStep(
                            id: "codex-step-\(seq)",
                            kind: .tool,
                            tool: DeckToolSummary(name: cleanName, detail: detail),
                            itemID: callID
                        )
                    ], prefix: "codex", seq: &seq, into: &state.turns)
                }
            } else if ptype == "function_call_output" || ptype == "custom_tool_call_output" {
                let callID = payload["call_id"] as? String
                let outText = (payload["output"] as? String) ?? extractCodexJoinedText(payload["output"])
                attachCodexToolOutput(callID: callID, output: outText)
            } else if !facts.usesItemEvents && (ptype == "agent_message" || (recordType == "event_msg" && payload["message"] != nil)) {
                if let msg = payload["message"] as? String {
                    let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        seq += 1
                        appendOrMergeAssistantSteps([
                            DeckTimelineStep(
                                id: "codex-step-\(seq)",
                                kind: .text,
                                text: truncateMessage(trimmed)
                            )
                        ], prefix: "codex", seq: &seq, into: &state.turns)
                    }
                }
            }
        }
    }

    /// Antigravity's (`agy`) log (`parseAntigravityLog`) as a fold (`DeckLogFold`).
    struct AntigravityLogFold: DeckLogFold {
        /// The log keeps tool arguments as JSON values (the full log), not JSON-encoded.
        var rawArguments = false
        var prefix: String { "agy" }

        struct State: DeckLogFoldState {
            var turns: [DeckTranscriptTurn] = []
            /// Calls carry no id: each `GENERIC` record that follows is the result of the next call
            /// still waiting for one, in order.
            var awaitingResult: [String] = []
            /// Background tasks by their id ("<conversation>/task-40"), to the call that started them.
            var callByTask: [String: String] = [:]
        }

        func initialState() -> State { State() }
        func initialFacts() -> DeckNoLogFacts { DeckNoLogFacts() }

        func parse(_ record: TailRecord) -> [String: Any]? {
            guard let data = record.line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }

        func gather(_ object: [String: Any], offset: Int, into facts: inout DeckNoLogFacts) {}
        func firstAffected(old: DeckNoLogFacts, new: DeckNoLogFacts, state: State, foldedBefore: Int) -> Int? { nil }

        func fold(_ object: [String: Any]?, offset: Int, facts: DeckNoLogFacts, into state: inout State) {
            func updateTool(_ itemID: String, _ change: (inout DeckToolSummary) -> Void) {
                for t in state.turns.indices.reversed() where state.turns[t].kind == .assistant {
                    guard let s = state.turns[t].steps.lastIndex(where: { $0.itemID == itemID }),
                          var tool = state.turns[t].steps[s].tool else { continue }
                    change(&tool)
                    state.turns[t].steps[s].tool = tool
                    return
                }
            }

            var seq = offset
            guard let obj = object else {
                return
            }

            let entryType = (obj["type"] as? String) ?? ""
            let role = (obj["role"] as? String) ?? ""

            // A tool's result: its output, exit code or error, or that it went to the background.
            if entryType == "GENERIC" {
                guard !state.awaitingResult.isEmpty else { return }
                let itemID = state.awaitingResult.removeFirst()
                let status = (obj["status"] as? String) ?? ""
                let content = antigravityResultText((obj["content"] as? String) ?? "")
                updateTool(itemID) { tool in
                    if status == "ERROR" || status == "INVALID" {
                        tool.isError = true
                        tool.output = truncate((obj["error"] as? String) ?? content, maxChars: 2400)
                        return
                    }
                    if status == "RUNNING", let range = content.range(of: "background task with task id: ") {
                        let taskID = content[range.upperBound...].prefix { !$0.isWhitespace }
                        state.callByTask[String(taskID)] = itemID
                        tool.resultSummary = "后台运行中"
                        return
                    }
                    let (exitCode, output) = antigravityCommandResult(content)
                    if let exitCode { tool.exitCode = exitCode }
                    if !output.isEmpty { tool.output = truncate(output, maxChars: 2400) }
                }
                return
            }

            // Injected notices (reminders, board pings, hook context) are not shown, as in the
            // terminal; a background task's end completes the call that started it.
            if entryType == "SYSTEM_MESSAGE" {
                let content = (obj["content"] as? String) ?? ""
                for finish in antigravityTaskFinishes(content) {
                    guard let itemID = state.callByTask[finish.taskID] else { continue }
                    updateTool(itemID) { tool in
                        tool.resultSummary = nil
                        let (exitCode, output) = antigravityCommandResult(finish.result)
                        if let exitCode { tool.exitCode = exitCode }
                        if !output.isEmpty { tool.output = truncate(output, maxChars: 2400) }
                    }
                }
                return
            }

            if entryType == "ERROR_MESSAGE", let error = obj["error"] as? String, !error.isEmpty {
                seq += 1
                state.turns.append(DeckTranscriptTurn(id: "agy-err-\(seq)", kind: .system, text: truncate(error, maxChars: 600)))
                return
            }
            if entryType == "CHECKPOINT" { return }

            // 1. User Input
            if entryType == "USER_INPUT" || role == "user" || obj["user_request"] != nil {
                let rawContent = (obj["user_request"] as? String)
                    ?? (obj["content"] as? String)
                    ?? (obj["text"] as? String)
                    ?? ""
                let stripped = stripUserRequestTags(rawContent)
                // Pasted images: files Antigravity keeps in the session's `.user_uploaded`.
                let images = ((obj["media"] as? [[String: Any]]) ?? []).compactMap { media -> DeckTurnImage? in
                    guard let uri = media["uri"] as? String, (media["mime_type"] as? String)?.hasPrefix("image/") ?? true else { return nil }
                    let path = uri.hasPrefix("file://") ? (URL(string: uri)?.path ?? "") : uri
                    guard path.hasPrefix("/") else { return nil }
                    return DeckTurnImages.shared.image(file: path, mediaType: media["mime_type"] as? String)
                }
                guard !stripped.isEmpty || !images.isEmpty else { return }
                seq += 1
                state.turns.append(
                    DeckTranscriptTurn(
                        id: "agy-u-\(seq)",
                        kind: .user,
                        text: truncateMessage(stripped),
                        images: images
                    )
                )
                return
            }

            // 2. Antigravity `PLANNER_RESPONSE`
            if entryType == "PLANNER_RESPONSE" {
                // A request that failed and was retried: the answer replaces the error.
                while state.turns.last?.id.hasPrefix("agy-err-") == true { state.turns.removeLast() }
                var newSteps: [DeckTimelineStep] = []

                let rawText = DeckLocalTrackAReader.antigravityReplyText((obj["content"] as? String)
                    ?? (obj["response"] as? String)
                    ?? (obj["text"] as? String)
                    ?? "")
                let rawCalls = (obj["tool_calls"] as? [[String: Any]]) ?? []

                if let rawThink = obj["thinking"] as? String {
                    let t = rawThink.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty {
                        seq += 1
                        // Gemini's thought summary, when the step says nothing else, is what it
                        // tells the reader it is doing: a remark between the calls.
                        let narrates = reasoningIsNarration(t, model: obj["model"] as? String, stepHasText: !rawText.isEmpty)
                        newSteps.append(DeckTimelineStep(
                            id: "agy-step-\(seq)",
                            kind: narrates ? .commentary : .thinking,
                            text: narrates ? truncateMessage(t) : truncate(t, maxChars: 2400)
                        ))
                    }
                }

                if !rawText.isEmpty {
                    seq += 1
                    newSteps.append(DeckTimelineStep(
                        id: "agy-step-\(seq)",
                        kind: rawCalls.isEmpty ? .text : .commentary,
                        text: truncateMessage(rawText)
                    ))
                }

                for call in rawCalls {
                    let name = (call["name"] as? String) ?? "tool"
                    let args = call["args"] as? [String: Any]
                    seq += 1
                    let itemID = (call["id"] as? String) ?? "agy-call-\(seq)"
                    state.awaitingResult.append(itemID)
                    newSteps.append(DeckTimelineStep(
                        id: "agy-step-\(seq)",
                        kind: .tool,
                        tool: antigravityTool(name: name, args: args, rawArguments: rawArguments),
                        itemID: itemID
                    ))
                }

                guard !newSteps.isEmpty else { return }
                appendOrMergeAssistantSteps(newSteps, prefix: "agy", seq: &seq, into: &state.turns)
                // The model the step ran on, its effort at the end of the id (`gemini-4-neon-xhigh`):
                // what the tab runs while its status line does not show it.
                if let logged = (obj["model"] as? String)?.trimmingCharacters(in: .whitespaces), !logged.isEmpty,
                   let last = state.turns.indices.last, state.turns[last].kind == .assistant {
                    let split = DeckRunningModel.antigravitySplitModelEffort(logged)
                    state.turns[last].model = split?.model ?? logged
                    state.turns[last].effort = split?.effort
                }
                return
            }

            // 3. Legacy schema fallback (`thought`, `tool_name`, `response`)
            var legacySteps: [DeckTimelineStep] = []
            if let rawThought = obj["thought"] as? String {
                let t = rawThought.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    seq += 1
                    legacySteps.append(DeckTimelineStep(
                        id: "agy-step-\(seq)",
                        kind: .thinking,
                        text: truncate(t, maxChars: 2400)
                    ))
                }
            }
            if let toolName = obj["tool_name"] as? String, !toolName.isEmpty {
                let summary = (obj["summary"] as? String) ?? ""
                seq += 1
                legacySteps.append(DeckTimelineStep(
                    id: "agy-step-\(seq)",
                    kind: .tool,
                    tool: DeckToolSummary(name: toolName, detail: truncate(summary, maxChars: 160))
                ))
            }
            let legacyText = ((obj["response"] as? String) ?? (obj["text"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !legacyText.isEmpty {
                seq += 1
                legacySteps.append(DeckTimelineStep(
                    id: "agy-step-\(seq)",
                    kind: .text,
                    text: truncateMessage(legacyText)
                ))
            }
            if !legacySteps.isEmpty {
                appendOrMergeAssistantSteps(legacySteps, prefix: "agy", seq: &seq, into: &state.turns)
            }
        }
    }
}
