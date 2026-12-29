import Foundation

/// Client-side Track B fallback parser so FugueDeck still renders rich structured
/// conversation cards & approval banners even when connected to an older remote
/// `fugue-server` that doesn't expose `block.transcript` yet.
public enum DeckTranscriptFallback {
    private static let dcsRegex = try! NSRegularExpression(pattern: "\\x1B[P^_X][\\s\\S]*?(?:\\x1B\\\\|\\x07)")
    private static let oscRegex = try! NSRegularExpression(pattern: "\\x1B\\][^\\x07\\x1B]*(?:\\x07|\\x1B\\\\)")
    private static let csiRegex = try! NSRegularExpression(pattern: "\\x1B\\[[0-?]*[ -/]*[@-~]")
    private static let charsetRegex = try! NSRegularExpression(pattern: "\\x1B[()#%+\\-./*][0-9A-Za-z]")
    private static let twoByteEscRegex = try! NSRegularExpression(pattern: "\\x1B[@-Z\\\\\\-_78=>]")

    public static func stripANSI(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        // Captures often arrive as plain text, and several parsers also
        // accept a screen another parser has already cleaned.
        if text.utf8.contains(0x1b) {
            for re in [dcsRegex, oscRegex, csiRegex, charsetRegex, twoByteEscRegex] {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
            }
        }
        text = text.replacingOccurrences(of: "\r", with: "")
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .newlines)
    }

    private static let plainShellNames: Set<String> = [
        "zsh", "bash", "sh", "fish", "dash", "ksh", "csh", "tcsh",
        "nu", "nushell", "pwsh", "powershell", "login", "cmd"
    ]

    private static let wrapperRuntimeNames: Set<String> = [
        "node", "nodejs", "bun", "deno", "python", "python3", "electron", "ruby", "env"
    ]

    /// Normalizes a process name (basename, lowercased, stripping leading login-shell `-`).
    private static func normalizedProgram(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? trimmed
        // Plain string work: this runs for every sidebar row on every refresh, and building a
        // file URL resolves the path against the file system.
        let base = (firstToken as NSString).lastPathComponent.lowercased()
        return base.hasPrefix("-") ? String(base.dropFirst()) : base
    }

    private static func matchKnownAgent(in text: String) -> String? {
        let low = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty else { return nil }
        if low.contains("claude") { return "Claude Code" }
        if low.contains("codex") { return "Codex" }
        if low.contains("traex") || low.contains("trae-cli") || low.contains("trae-agent")
            || low == "trae" || low.hasPrefix("trae ") || low.hasPrefix("trae ·") {
            return "TRAE"
        }
        if low == "agy" || low.hasPrefix("agy ") || low.contains("/agy") || low.contains("antigravity") {
            return "Antigravity"
        }
        // Cursor's CLI runs as `cursor-agent` or the `agent` its newer installs link, and calls
        // itself "Grok Build" in its title. A process literally named `grok` is another program.
        if low.contains("cursor-agent") || low == "cursor" || low.hasPrefix("cursor ") || low == "agent"
            || low.contains("grok build") || low.contains("grok-build") {
            return "Cursor"
        }
        if low == "grok" || low.hasPrefix("grok ") || low.contains("/grok") {
            return "Grok"
        }
        return nil
    }

    /// Returns the coding agent display name ONLY when the block is actively running an Agent
    /// (returns `nil` for plain shells like zsh/bash/sh/fish or regular CLI tools like vim/htop).
    public static func detectedKnownAgent(
        programName: String,
        title: String,
        statuses: [String: DeckProgramStatus] = [:],
        activityAgent: String? = nil
    ) -> String? {
        let prog = normalizedProgram(programName)

        // Interactive shells (zsh, bash, sh, fish, …) are never considered in Agent state,
        // even if a previous agent left stale OSC title text behind after exiting.
        if plainShellNames.contains(prog) {
            return nil
        }

        // 1. Direct agent binary name (claude, codex, traex, agy, cursor-agent or agent)
        if let direct = matchKnownAgent(in: prog) {
            return direct
        }

        // 2. Explicit OSC 7501 / hook status reported by a running agent
        for status in statuses.values {
            if let fromApp = matchKnownAgent(in: status.app) { return fromApp }
            if let fromID = matchKnownAgent(in: status.id) { return fromID }
        }

        // 2b. The agent fugue-server's activity names (`activity.agent`): a Cursor agent runs as
        // `node` and may report no status, so neither its program nor its title names it.
        if let activityAgent, let fromActivity = matchKnownAgent(in: activityAgent) {
            return fromActivity
        }

        // 3. Wrapper runtimes (node, bun, python, …) or empty program_name: inspect terminal title
        if prog.isEmpty || wrapperRuntimeNames.contains(prog) {
            if let fromTitle = matchKnownAgent(in: title) {
                return fromTitle
            }
            // Claude Code sets OSC titles beginning with ✳ or Braille spinner while running under `node`
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTitle.hasPrefix("✳") || trimmedTitle.hasPrefix("✻") {
                return "Claude Code"
            }
        }

        return nil
    }

    public static func detectAgentName(programName: String, title: String) -> String {
        if let known = detectedKnownAgent(programName: programName, title: title) {
            return known
        }
        return programName.isEmpty ? "Terminal" : programName
    }

    /// The `source` of a conversation read off the terminal's screen.
    public static let screenSource = "track_b_terminal"

    public static func buildTranscript(
        block: DeckBlockSnapshot,
        rawTerminalOutput: String
    ) -> DeckStructuredTranscript {
        let plain = stripANSI(rawTerminalOutput)
        let agentName = block.agentName
        let approval = detectApproval(plain)
        let activity = inferActivity(block: block, plain: plain, hasApproval: approval != nil)
        let turns = parseTurns(plain)
        return DeckStructuredTranscript(
            agent_name: agentName,
            activity: activity,
            source: screenSource,
            source_path: nil,
            approval: approval,
            turns: turns,
            viewport_tail: plain
        )
    }

    /// An error an agent printed in reply to the prompt above it, and that prompt: agy prints
    ///
    ///     > asdasd
    ///
    ///     ⚠ failed to construct executor: unknown model key …
    ///     Error ID: b7487846-…
    ///
    /// and writes neither to its log when it fails before starting the turn. Only the last `⚠`
    /// near the bottom of the screen counts, and only when the prompt echo is right above it:
    /// a later exchange leaves the old error behind the newer prompt.
    public static func detectPromptError(_ plain: String) -> (prompt: String, message: String)? {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .suffix(40)
        let window = Array(lines)
        guard let errorIndex = window.lastIndex(where: { $0.hasPrefix("⚠") }) else { return nil }

        // The prompt echo above it: blank lines, then the prompt (it may wrap onto a few lines).
        var index = errorIndex - 1
        while index >= 0, window[index].isEmpty { index -= 1 }
        var promptLines: [String] = []
        while index >= 0, promptLines.count < 8 {
            let line = window[index]
            if line.hasPrefix("> ") || line.hasPrefix("❯ ") {
                promptLines.insert(String(line.dropFirst(2)), at: 0)
                break
            }
            guard !line.isEmpty, !line.hasPrefix("─"), !line.hasPrefix("⚠") else { return nil }
            promptLines.insert(line, at: 0)
            index -= 1
        }
        guard index >= 0, let first = promptLines.first, !first.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        // The error, with the lines that continue it ("Error ID: …"), up to a blank line.
        var messageLines = [String(window[errorIndex].dropFirst()).trimmingCharacters(in: .whitespaces)]
        var next = errorIndex + 1
        while next < window.count, !window[next].isEmpty, messageLines.count < 6 {
            messageLines.append(window[next])
            next += 1
        }
        let message = messageLines.joined(separator: "\n")
        guard !message.isEmpty else { return nil }

        // A prompt echoed below the error means the user has moved on. The input box also starts
        // with "> ", but its bottom border follows it.
        for later in next..<window.count where window[later].hasPrefix(">") || window[later].hasPrefix("❯") {
            let following = window[(later + 1)...].first(where: { !$0.isEmpty })
            if let following, !following.hasPrefix("─") { return nil }
        }
        return (promptLines.joined(separator: "\n").trimmingCharacters(in: .whitespaces), message)
    }

    /// The words agents ask for a confirmation with, for one whose choices are not read. A hint row
    /// alone ("press enter to confirm", "enter confirm") is not one: a list the user opened
    /// (TRAE's models) ends with it too.
    private static let confirmations = ["do you trust", "allow once", "approve?", "[y/n]", "do you want to proceed"]

    /// What an agent asks the user to confirm, in its own words. A dialog whose choices are read
    /// has its own card instead (`DeckAgentInterstitial.applied`).
    public static func detectApproval(_ plain: String) -> DeckApprovalPrompt? {
        if let dialog = detectNumberedPermissionDialog(plain) { return dialog }
        let confirm = DeckApprovalChoice(label: "确认 (Enter)", sequence: "\r", is_primary: true, is_danger: false)
        let cancel = DeckApprovalChoice(label: "取消 (Esc)", sequence: "\u{1B}", is_primary: false, is_danger: true)
        if let dialog = DeckPermissionDialog.read(plain) {
            return DeckApprovalPrompt(message: dialog.message, choices: [confirm, cancel])
        }
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let asks = lines.indices.filter({ !lines[$0].isEmpty }).suffix(10).last(where: { index in
            let low = lines[index].lowercased()
            return confirmations.contains(where: low.contains)
        }) else { return nil }
        // What it asks about: the lines right above, as far as they belong to it.
        var from = asks
        while from > 0, asks - from < 5, !lines[from - 1].isEmpty, !lines[from - 1].allSatisfy({ "─━═-_▔▁".contains($0) }) { from -= 1 }
        let preferY = lines[from...asks].contains { $0.lowercased().contains("[y/n]") }
        return DeckApprovalPrompt(
            message: lines[from...asks].joined(separator: "\n"),
            choices: [
                DeckApprovalChoice(label: confirm.label, sequence: confirm.sequence, is_primary: !preferY, is_danger: false),
                DeckApprovalChoice(label: "允许 (y)", sequence: "y\r", is_primary: preferY, is_danger: false),
                cancel
            ]
        )
    }

    /// Claude Code's permission dialog: what it wants to do, "Do you want to proceed?" (or "…make
    /// this edit…?") and numbered choices, each picked by its number key:
    ///
    ///      Bash command
    ///      echo deck-probe > probe.txt
    ///      Do you want to proceed?
    ///      ❯ 1. Yes
    ///        2. Yes, and always allow access to … from this project
    ///        3. Yes, and switch to auto mode · auto mode handles these prompts for you
    ///        4. No
    ///      Esc to cancel · Tab to amend · ctrl+x r to report unwanted prompt
    static func detectNumberedPermissionDialog(_ plain: String) -> DeckApprovalPrompt? {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(40)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let questionIndex = lines.lastIndex(where: { $0.hasPrefix("Do you want") && $0.hasSuffix("?") }) else {
            return nil
        }
        var options: [(number: Int, text: String)] = []
        for line in lines[(questionIndex + 1)...] {
            var text = line
            if text.hasPrefix("❯") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if let dot = text.firstIndex(of: "."),
               let number = Int(text[..<dot]),
               number == options.count + 1 {
                options.append((number, String(text[text.index(after: dot)...]).trimmingCharacters(in: .whitespaces)))
            } else if text.lowercased().hasPrefix("esc to cancel") {
                break
            }
        }
        guard options.count >= 2, options.count <= 9 else { return nil }

        // What it wants to do: the lines between the dialog's top rule and the question.
        var context: [String] = []
        for line in lines[..<questionIndex].reversed() {
            if line.count >= 8, line.allSatisfy({ $0 == "─" || $0 == "━" }) { break }
            if line.isEmpty || line.allSatisfy({ $0 == "╌" || $0 == "-" || $0 == "┄" }) { continue }
            context.insert(line, at: 0)
            if context.count >= 6 { break }
        }
        let message = (context + [lines[questionIndex]]).joined(separator: "\n")
        let choices = options.map { option -> DeckApprovalChoice in
            let label = option.text.count > 44 ? String(option.text.prefix(43)) + "…" : option.text
            return DeckApprovalChoice(
                label: "\(option.number). \(label)",
                sequence: String(option.number),
                is_primary: option.number == 1,
                is_danger: option.text.lowercased().hasPrefix("no")
            )
        }
        return DeckApprovalPrompt(message: message, choices: choices)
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

    public static func parseTurns(_ plain: String) -> [DeckTranscriptTurn] {
        var turns: [DeckTranscriptTurn] = []
        var pendingSteps: [DeckTimelineStep] = []
        var textLines: [String] = []
        var seq = 0

        func flushBufferedText(asCommentary: Bool) {
            let joined = textLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            textLines.removeAll()
            guard !joined.isEmpty else { return }
            seq += 1
            pendingSteps.append(DeckTimelineStep(
                id: "fb-s-\(seq)",
                kind: asCommentary ? .commentary : .text,
                text: joined
            ))
        }

        func flushAssistant() {
            flushBufferedText(asCommentary: false)
            guard !pendingSteps.isEmpty else { return }
            if let lastNonTextIdx = pendingSteps.lastIndex(where: { $0.kind == .thinking || $0.kind == .tool }) {
                for idx in pendingSteps.indices where idx < lastNonTextIdx && pendingSteps[idx].kind == .text {
                    pendingSteps[idx].kind = .commentary
                }
            }
            let thoughts = pendingSteps.filter { $0.kind == .thinking }.compactMap(\.text)
            let tools = pendingSteps.filter { $0.kind == .tool }.compactMap(\.tool)
            let texts = pendingSteps.filter { $0.kind == .text }.compactMap(\.text)
            seq += 1
            turns.append(DeckTranscriptTurn(
                id: "fb-a-\(seq)",
                kind: .assistant,
                text: texts.joined(separator: "\n\n"),
                thinking: thoughts.isEmpty ? nil : thoughts.joined(separator: "\n\n"),
                tools: tools,
                steps: pendingSteps
            ))
            pendingSteps.removeAll()
        }

        for raw in plain.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !textLines.isEmpty { textLines.append("") }
                continue
            }
            if trimmed.count >= 8 && trimmed.allSatisfy({ "─━═-_".contains($0) }) { continue }
            let low = trimmed.lowercased()
            if low.hasPrefix("? for shortcuts") || low.hasPrefix("auto ·") || low.hasPrefix("> auto mode:") {
                continue
            }

            let promptPrefixes = ["> ", "❯ ", "› ", "→ "]
            if let matchedPrefix = promptPrefixes.first(where: { trimmed.hasPrefix($0) }),
               trimmed.count > matchedPrefix.count + 2 {
                let promptBody = String(trimmed.dropFirst(matchedPrefix.count)).trimmingCharacters(in: .whitespaces)
                if !promptBody.isEmpty {
                    flushAssistant()
                    seq += 1
                    turns.append(DeckTranscriptTurn(
                        id: "fb-u-\(seq)",
                        kind: .user,
                        text: promptBody
                    ))
                    continue
                }
            }

            if let first = trimmed.first, "●○▸•".contains(first) {
                let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                let bodyLow = body.lowercased()
                if bodyLow.hasPrefix("thought") || bodyLow.hasPrefix("thinking") {
                    flushBufferedText(asCommentary: true)
                    seq += 1
                    pendingSteps.append(DeckTimelineStep(
                        id: "fb-s-\(seq)",
                        kind: .thinking,
                        text: body
                    ))
                    continue
                }
                let toolPrefixes = ["ran", "explored", "read", "edited", "created", "searched", "bash", "edit", "write", "grep", "search"]
                if toolPrefixes.contains(where: { bodyLow.hasPrefix($0) }) {
                    flushBufferedText(asCommentary: true)
                    let parts = body.split(separator: " ", maxSplits: 1).map(String.init)
                    seq += 1
                    pendingSteps.append(DeckTimelineStep(
                        id: "fb-s-\(seq)",
                        kind: .tool,
                        tool: DeckToolSummary(
                            name: parts.first ?? "Tool",
                            detail: parts.count > 1 ? parts[1] : ""
                        )
                    ))
                    continue
                }
            }

            if let at = trimmed.firstIndex(of: "@"),
               let colon = trimmed[at...].firstIndex(of: ":"),
               (trimmed[colon...].contains("$ ") || trimmed.hasSuffix("$") || trimmed[colon...].contains("# ")) {
                flushAssistant()
                seq += 1
                turns.append(DeckTranscriptTurn(id: "fb-c-\(seq)", kind: .command, text: trimmed))
                continue
            }

            textLines.append(trimmed)
        }

        flushAssistant()
        return withScreenNotice(Array(turns.suffix(60)))
    }

    /// The id of the marker on top of a conversation read off the screen.
    static let screenNoticeID = "fb-screen-notice"

    /// A conversation read off the terminal's screen holds only what the screen shows: its first
    /// answer usually starts part-way through, and nothing says so. A marker on top says it, so
    /// the part shown is not taken for the whole message. No marker over prompts alone.
    public static func withScreenNotice(_ turns: [DeckTranscriptTurn]) -> [DeckTranscriptTurn] {
        guard turns.first?.id != screenNoticeID, turns.contains(where: { $0.kind == .assistant }) else { return turns }
        return [DeckTranscriptTurn(id: screenNoticeID, kind: .notice, text: "以下读自终端屏幕，屏幕外的内容未显示")] + turns
    }
}
