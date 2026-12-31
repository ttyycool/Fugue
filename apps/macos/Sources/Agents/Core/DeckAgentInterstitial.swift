import Foundation

/// A screen an agent's terminal UI shows before it takes a prompt, and that only the user can
/// answer: "trust this folder", hooks to review, an update to install.
///
/// Until it is answered the agent reads no prompt, and a prompt typed into it does harm: its
/// Enter picks the highlighted option (Codex's update screen runs the update and exits; Claude
/// Code's trust dialog highlights "No, exit"; TRAE's highlights "Yes, continue"). Deck reads it
/// off the screen, shows it as a card with the screen's own options, and answers with the keys
/// the agent expects: arrows to the option, then Enter, or the option's own key (Cursor).
///
/// Claude Code also stops a running session on such a screen: a dialog under a coloured rule,
/// with its heading, what it says and numbered options ("Session paused" when its safeguards
/// flag the session, a model or usage limit asking what to do). Until it is answered Claude does
/// nothing, and Deck showed only "思考中".
///
/// So does any agent that asks before it acts: may it run this command, make this edit, reach
/// this host (`DeckPermissionDialog`). The card shows what it asks about, and its own choices.
public struct DeckAgentInterstitial: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case folderTrust
        case hooksReview
        case updateAvailable
        /// Claude Code's "Session paused": its safeguards flagged the session.
        case sessionPaused
        /// Any other dialog that waits on a numbered choice.
        case choiceDialog
        /// An agent asking whether it may do something (run a command, edit a file).
        case permission
    }

    public struct Option: Codable, Equatable, Sendable, Identifiable {
        public enum Role: String, Codable, Sendable {
            /// Trusts the folder or the hooks.
            case accept
            /// Leaves things untrusted, or quits.
            case decline
            /// Not now (an update).
            case skip
            case other
        }

        public var label: String
        public var role: Role
        /// A key that picks the option at once (Cursor's `a` / `q`); nil: arrows, then Enter.
        public var hotkey: String?

        public var id: String { label }
    }

    public var kind: Kind
    /// What it is about, for the card's heading.
    public var title: String
    /// The agent's own words: the question and what it explains.
    public var prompt: String
    public var options: [Option]
    /// The option the agent has highlighted, nil when the screen does not show it.
    public var highlighted: Int?
    /// The dialog's own heading ("Session paused"), for a Claude Code dialog.
    public var heading: String? = nil
    /// Its "Details: `[frontier_llm]`" line: "[frontier_llm]".
    public var details: String? = nil

    /// What to call it in a message: the dialog's own heading ("Session paused"), else the title.
    public var subject: String { heading ?? title }

    /// A dialog the agent opened in the middle of a session (not one at its start).
    public var isSessionDialog: Bool { kind == .sessionPaused || kind == .choiceDialog }

    /// Whether Return goes only once the highlight stands on the option: these answer for one
    /// thing (this tool, this command), and the next question can look the same.
    public var isAnsweredInSteps: Bool { isToolPermission || kind == .permission }

    /// The update screen's "Skip": not now, ask again next time.
    public var skipUpdateIndex: Int? {
        guard kind == .updateAvailable else { return nil }
        return options.firstIndex { $0.label.lowercased() == "skip" }
            ?? options.firstIndex { $0.role == .skip }
    }

    /// The keys that pick option `index`, nil when they cannot be known from the screen.
    public func keys(toChoose index: Int) -> [String]? {
        guard options.indices.contains(index) else { return nil }
        if let hotkey = options[index].hotkey { return [hotkey] }
        guard let highlighted else { return nil }
        let moves = index > highlighted
            ? Array(repeating: "down", count: index - highlighted)
            : Array(repeating: "up", count: highlighted - index)
        return moves + ["enter"]
    }

    /// The same screen as `other`, as far as answering goes: same kind, same options.
    public func sameChoices(as other: DeckAgentInterstitial) -> Bool {
        guard kind == other.kind, options.map(\.label) == other.options.map(\.label) else { return false }
        // Codex asks for every command with the same choices: what it asks about counts too. A
        // host's transcript has no blank rows, and there more can be read above a question.
        if kind == .permission {
            return heading == other.heading && prompt.isEmpty == other.prompt.isEmpty
                && (prompt.hasSuffix(other.prompt) || other.prompt.hasSuffix(prompt))
        }
        return !isToolPermission || (heading == other.heading && prompt == other.prompt)
    }

    /// `transcript` with the screen's interstitial, if one is up: it replaces the generic
    /// approval banner, and the agent waits for the user. A conversation read off the screen
    /// (no agent log yet) ends above it: the screen's own text and options are the card's, and
    /// its highlighted option ("❯ No, exit") is not a prompt the user sent.
    public static func applied(to transcript: DeckStructuredTranscript, screen: String) -> DeckStructuredTranscript {
        var out = transcript
        // A host's server reads the screen the same way, and does not mark it.
        if transcript.source == DeckTranscriptFallback.screenSource {
            out.turns = DeckTranscriptFallback.withScreenNotice(out.turns)
        }
        let located = locate(screen)
        out.interstitial = located?.gate
        // A host whose server is older says only that there is something to confirm, for a list
        // the user opened too.
        if out.approval?.message == "Agent 正在等待你的确认" { out.approval = DeckTranscriptFallback.detectApproval(screen) }
        if let located {
            out.approval = nil
            // A live permission menu owns the keyboard, even if the agent
            // log still contains an earlier unanswered question.
            if located.gate.isAnsweredInSteps { out.pending_question = nil }
            // Claude's own state can still read "working" (a request it retried): the dialog is
            // what it waits on now.
            if out.activity != .working || located.gate.isSessionDialog || located.gate.kind == .permission {
                out.activity = .waiting_for_user
            }
            if transcript.source == DeckTranscriptFallback.screenSource {
                let above = screen.split(separator: "\n", omittingEmptySubsequences: false).prefix(located.firstLine)
                out.turns = DeckTranscriptFallback.parseTurns(above.joined(separator: "\n"))
            }
        }
        return out
    }

    // MARK: - Reading the screen

    /// How far up from the bottom of the screen such a screen is looked for. The capture holds
    /// the scrollback too; the screen is its end.
    static let screenLines = 32

    /// The phrases that name each screen, lowercased, as the agents print them:
    /// - Codex 0.174 "Trust this folder? Codex can read, edit, and run files here…", under
    ///   "Folder access"; TRAE 0.219 "Do you trust the contents of this directory? Working with
    ///   untrusted contents comes with higher risk of prompt injection."
    /// - Claude Code 2.1 "Quick safety check: Is this a project you created or one you trust?",
    ///   earlier "Do you trust the files in this folder?"
    /// - Antigravity (agy) "Trust this folder?" / "Do you trust the contents of this project?"
    /// - Cursor Agent "Workspace Trust Required" … "Do you trust the contents of this directory?"
    /// - Codex / TRAE hooks: "1 hook is new or changed." "Hooks need review"
    /// - Codex / TRAE update: "✨ Update available! 0.173.0 -> 0.174.0"
    private static let phrases: [(Kind, [String])] = [
        (.updateAvailable, ["update available!"]),
        (.hooksReview, ["hooks need review", "hook is new or changed", "hooks are new or changed"]),
        (.folderTrust, [
            "do you trust the contents of this directory",
            "do you trust the contents of this project",
            "trust this folder?",
            "is this a project you created or one you trust",
            "do you trust the files in this folder",
            "workspace trust required",
        ]),
    ]

    /// Options as these screens label them, lowercased: lines with these words are options even
    /// without a number or a highlight in front.
    private static let knownLabels: Set<String> = [
        "yes, i trust this folder", "no, exit", "yes, proceed", "yes, continue", "no, quit",
        "trust and continue", "open restricted", "quit", "trust this workspace",
        "trust this workspace, but don't enable all mcp servers",
        "review hooks", "trust all and continue", "continue without trusting (hooks won't run)",
        "skip", "skip until next version",
    ]

    /// Cursor Agent's keys for its trust options (`Workspace Trust Required`).
    private static let cursorHotkeys: [String: String] = [
        "trust this workspace": "a",
        "trust this workspace, but don't enable all mcp servers": "w",
        "quit": "q",
    ]

    private static let highlightMarkers: Set<Character> = ["›", "❯", ">", "▶", "▸", "→"]

    public static func detect(_ plain: String) -> DeckAgentInterstitial? {
        locate(plain)?.gate
    }

    /// The interstitial on screen and the line of `plain` it starts at: its top rule, or its
    /// heading when it has none.
    static func locate(_ plain: String) -> (gate: DeckAgentInterstitial, firstLine: Int)? {
        var all = plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let last = all.last, last.trimmingCharacters(in: .whitespaces).isEmpty { all.removeLast() }
        let lines = Array(all.suffix(screenLines))
        let offset = all.count - lines.count
        guard !lines.isEmpty else { return nil }
        let lowered = lines.map { $0.lowercased() }

        if let question = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == toolPermissionHeading }) {
            if let first = lines[..<question].lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               let gate = toolPermission(lines, question: question, tool: lines[first].trimmingCharacters(in: .whitespaces)) {
                return (gate, offset + first)
            }
            // Do not let a partial tool menu fall through to a generic
            // numbered dialog while the terminal redraws.
            if lines[..<question].last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
                .trimmingCharacters(in: .whitespaces).hasPrefix("tool:") == true { return nil }
        }
        let asked = DeckPermissionDialog.read(screen: all)

        var found: (kind: Kind, line: Int)?
        for (kind, words) in phrases {
            if let index = lowered.firstIndex(where: { line in words.contains { line.contains($0) } }) {
                found = (kind, index)
                break
            }
        }
        // The words in the conversation above a question about something else are not a screen.
        guard let found, (asked?.firstLine ?? 0) <= offset + found.line else {
            return locateClaudeDialog(all) ?? asked.map { (permission($0), $0.firstLine) }
        }

        let isCursor = lowered.contains { $0.contains("workspace trust required") }
        var options: [Option] = []
        var optionLines: [Int] = []
        var highlighted: Int?
        var index = found.line
        while index < lines.count {
            if let parsed = parseOption(lines[index]) {
                let key = parsed.label.lowercased()
                options.append(Option(
                    label: parsed.label,
                    role: role(of: key),
                    hotkey: isCursor ? (parsed.hotkey ?? cursorHotkeys[key]) : parsed.hotkey
                ))
                optionLines.append(index)
                if parsed.highlighted { highlighted = options.count - 1 }
            }
            index += 1
        }
        // A screen with its options on it; prose mentioning the words is not one.
        guard (2...6).contains(options.count) else { return nil }
        // The options are the end of the screen (a hint line or two may follow), not a
        // conversation that quotes them with a composer below.
        guard let lastOption = optionLines.last, lines.count - 1 - lastOption <= 6 else { return nil }

        let gate = DeckAgentInterstitial(
            kind: found.kind,
            title: title(for: found.kind),
            prompt: promptText(lines: lines, phraseLine: found.line, firstOption: optionLines[0]),
            options: options,
            highlighted: highlighted
        )
        let rule = (max(0, found.line - 6)..<found.line).reversed().first { isRule(lines[$0]) }
        return (gate, offset + (rule ?? headingStart(lines: lines, phraseLine: found.line)))
    }

    /// The card of an agent's question with its choices.
    private static func permission(_ dialog: DeckPermissionDialog) -> DeckAgentInterstitial {
        let kind: Kind = dialog.asksPermission ? .permission : .choiceDialog
        return DeckAgentInterstitial(
            kind: kind,
            title: title(for: kind),
            prompt: dialog.about.joined(separator: "\n"),
            options: dialog.options.map { label in
                let role: Option.Role = DeckPermissionDialog.declines(label) ? .decline
                    : DeckPermissionDialog.accepts(label) ? .accept : .other
                return Option(label: label, role: role, hotkey: nil)
            },
            highlighted: dialog.highlighted,
            heading: dialog.question
        )
    }

    // MARK: - Antigravity tool permission menu

    static let toolPermissionHeading = "Grant requested permission?"
    public var isToolPermission: Bool { kind == .choiceDialog && heading == Self.toolPermissionHeading }

    /// The six labels have three different scopes. Only accept a complete
    /// menu, including the same tool on every scoped row. Narrow panes can
    /// wrap in the middle of a word. The footer is not part of the last row.
    private static func toolPermission(_ lines: [String], question: Int, tool: String) -> DeckAgentInterstitial? {
        guard tool.hasPrefix("tool:"), tool.count > 5,
            !tool.contains(where: { $0.isWhitespace }) else { return nil }
        let expected = [
            "Yes, grant permission",
            "Yes, and always grant permission for '\(tool)' in this conversation",
            "Yes, and always grant permission for '\(tool)' (Persist to settings.json)",
            "No, deny permission",
            "No, and always deny permission for '\(tool)' in this conversation",
            "No, and always deny permission for '\(tool)' (Persist to settings.json)"
        ]
        var rows: [String] = []
        var highlighted: Int?
        var footer = false
        for line in lines[(question + 1)...] {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if text.hasPrefix("↑/↓ Navigate") || text.hasPrefix("🤖") { footer = true; continue }
            guard !footer else { return nil }
            let selected = highlightMarkers.contains(text.first ?? " ")
            if selected { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
            let prefix = "\(rows.count + 1). "
            if text.hasPrefix(prefix) {
                if selected {
                    guard highlighted == nil else { return nil }
                    highlighted = rows.count
                }
                rows.append(String(text.dropFirst(prefix.count)))
            } else {
                guard !selected, !rows.isEmpty else { return nil }
                rows[rows.count - 1] += text
            }
        }
        guard let highlighted, rows.count == expected.count,
              zip(rows, expected).allSatisfy({ $0.filter { !$0.isWhitespace } == $1.filter { !$0.isWhitespace } }) else { return nil }
        return DeckAgentInterstitial(
            kind: .choiceDialog, title: "Antigravity 请求工具权限", prompt: tool,
            options: expected.map { Option(label: $0, role: .other, hotkey: nil) },
            highlighted: highlighted, heading: toolPermissionHeading)
    }

    /// Short scope labels fit in a narrow composer. The agent's original text
    /// stays on the option for screen comparison and the button's help. So does the key an
    /// option names for the terminal ("Yes, proceed (y)").
    public func buttonLabel(at index: Int) -> String {
        if kind == .permission {
            let label = options[index].label
            return DeckPermissionDialog.withoutKey(label) ?? label
        }
        let labels = ["仅允许这一次", "本次会话始终允许", "始终允许并保存到 settings.json",
                      "仅拒绝这一次", "本次会话始终拒绝", "始终拒绝并保存到 settings.json"]
        let label = isToolPermission && labels.indices.contains(index) ? labels[index] : options[index].label
        return isSessionDialog ? "\(index + 1). \(label)" : label
    }

    // MARK: - Claude Code's dialogs in a session

    /// How far up a Claude Code dialog is looked for: its message can wrap on a narrow terminal.
    static let dialogLines = 44

    /// A Claude Code dialog at the bottom of the screen: a rule (coloured on screen), the
    /// dialog's heading and what it says, and numbered options with one highlighted (`❯`), which
    /// end the screen (a hint line or two may follow; no input box does). Claude Code 2.1.339:
    ///
    ///     ✻ Waiting for API response · will retry in 0s · check your network
    ///     ────────────────────────────────────────────────
    ///       Session paused
    ///
    ///       Opus 5.5's safeguards flagged this session. … learn more: https://…
    ///
    ///       Details: `[frontier_llm]`
    ///
    ///       ❯ 1. Switch to Opus 5
    ///         2. Edit prompt and retry with Opus 5.5
    ///
    /// Not one: the permission dialog ("Do you want to proceed?", `DeckPermissionDialog`),
    /// AskUserQuestion's picker ("Type something.", its own card from Claude's log),
    /// the input box (a rule under it), a numbered list in a reply (the input box under it).
    static func locateClaudeDialog(_ all: [String]) -> (gate: DeckAgentInterstitial, firstLine: Int)? {
        let lines = Array(all.suffix(dialogLines))
        let offset = all.count - lines.count
        guard let lastOption = lines.indices.reversed().first(where: { numberedOption(lines[$0]) != nil }) else { return nil }
        // Below the options: blank lines and at most a few hints, no rule (the input box's) and
        // no prompt line.
        let below = lines[(lastOption + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard below.count <= 3, !below.contains(where: { isRule($0) || highlightMarkers.contains($0.first ?? " ") }) else { return nil }

        // The options, upwards from the last: numbered from 1, a wrapped or described line
        // between them at most.
        var found: [(line: Int, number: Int, label: String, highlighted: Bool)] = []
        var index = lastOption
        var gap = 0
        while index >= 0 {
            let line = lines[index]
            if let option = numberedOption(line) {
                if let next = found.first, option.number != next.number - 1 { return nil }
                found.insert((index, option.number, option.label, option.highlighted), at: 0)
                gap = 0
                if option.number == 1 { break }
            } else {
                gap += 1
                if gap > 2 || isRule(line) { return nil }
            }
            index -= 1
        }
        guard let first = found.first, first.number == 1, (2...9).contains(found.count),
              found.filter(\.highlighted).count == 1 else { return nil }
        let labels = found.map { $0.label.lowercased() }
        // AskUserQuestion / Cursor AskQuestion picker: its own card answers it.
        if labels.contains(where: { $0.hasPrefix("type something") || $0.hasPrefix("chat about this") || $0.hasPrefix("[") }) {
            return nil
        }
        if below.contains(where: {
            let lower = $0.lowercased()
            return lower.contains("answer questions (enter to select/next")
                || (lower.contains("↑/↓ option") && lower.contains("enter next/submit"))
        }) {
            return nil
        }

        // Up to the rule above: the heading and what the dialog says.
        guard let rule = (max(0, first.line - 30)..<first.line).reversed().first(where: {
            isRule(lines[$0]) && lines[$0].trimmingCharacters(in: .whitespaces).count >= 8
        }) else { return nil }
        let body = lines[(rule + 1)..<first.line].map { $0.trimmingCharacters(in: .whitespaces) }
        let hints = below.joined(separator: " ").lowercased()
        if body.contains(where: { $0.hasPrefix("Do you want") && $0.hasSuffix("?") }) || hints.contains("tab to amend") {
            return nil
        }
        if body.contains(where: { $0.contains("☐") || $0.contains("☒") || $0.contains("✔ Submit") }) { return nil }
        guard let headingIndex = body.firstIndex(where: { !$0.isEmpty }) else { return nil }
        let heading = body[headingIndex]

        var details: String?
        var text: [String] = []
        for line in body[(headingIndex + 1)...] {
            if line.hasPrefix("Details:") {
                details = String(line.dropFirst("Details:".count))
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "`")))
                continue
            }
            text.append(line)
        }
        let paused = heading.lowercased() == "session paused"
            || body.contains { $0.lowercased().contains("safeguards flagged this session") }
        let highlighted = found.firstIndex(where: \.highlighted)
        let gate = DeckAgentInterstitial(
            kind: paused ? .sessionPaused : .choiceDialog,
            title: paused ? "Agent 暂停了这个会话" : "Agent 在等你选择",
            prompt: unwrapped(text),
            options: found.map { Option(label: $0.label, role: .other, hotkey: nil) },
            highlighted: highlighted,
            heading: heading,
            details: details?.isEmpty == true ? nil : details
        )
        return (gate, offset + rule)
    }

    /// "❯ 1. Switch to Opus 5" / "2. Edit prompt and retry": a numbered option of a dialog.
    private static func numberedOption(_ raw: String) -> (number: Int, label: String, highlighted: Bool)? {
        var text = Substring(raw.trimmingCharacters(in: .whitespaces))
        var highlighted = false
        if text.first == "❯" {
            highlighted = true
            text = text.dropFirst().drop(while: { $0 == " " })
        }
        let digits = text.prefix(while: \.isNumber)
        guard (1...2).contains(digits.count), let number = Int(digits) else { return nil }
        text = text.dropFirst(digits.count)
        guard text.first == "." || text.first == ")" else { return nil }
        text = text.dropFirst()
        guard text.first == " " else { return nil }
        let label = text.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 120 else { return nil }
        return (number, label, highlighted)
    }

    /// What a dialog says, as paragraphs: the lines the terminal wrapped joined again.
    private static func unwrapped(_ lines: [String]) -> String {
        var paragraphs: [String] = []
        var current = ""
        for line in lines {
            if line.isEmpty {
                if !current.isEmpty { paragraphs.append(current); current = "" }
                continue
            }
            if current.isEmpty {
                current = line
            } else {
                let joinsWide = !(current.last?.isASCII ?? true) && !(line.first?.isASCII ?? true)
                current += joinsWide ? line : " " + line
            }
        }
        if !current.isEmpty { paragraphs.append(current) }
        return paragraphs.prefix(8).joined(separator: "\n\n")
    }

    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed.allSatisfy { "─━═-_▔▁".contains($0) }
    }

    private static func parseOption(_ raw: String) -> (label: String, highlighted: Bool, hotkey: String?)? {
        var text = Substring(raw.trimmingCharacters(in: .whitespaces))
        var highlighted = false
        if let first = text.first, highlightMarkers.contains(first) {
            highlighted = true
            text = text.dropFirst().drop(while: { $0 == " " })
        }
        var numbered = false
        if let first = text.first, first.isNumber, text.dropFirst().first == "." || text.dropFirst().first == ")" {
            numbered = true
            text = text.dropFirst(2).drop(while: { $0 == " " })
        }
        var hotkey: String?
        // "[a] Trust this workspace" / "(a) Trust this workspace"
        if text.count > 4, let open = text.first, open == "[" || open == "(",
           text.dropFirst(2).first == (open == "[" ? "]" : ")"), let key = text.dropFirst().first, key.isLetter {
            hotkey = String(key).lowercased()
            text = text.dropFirst(3).drop(while: { $0 == " " })
        }
        let label = text.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 90 else { return nil }
        let key = label.lowercased()
        let known = knownLabels.contains(key) || key.hasPrefix("update now")
        guard known || (numbered && (highlighted || label.count <= 60)) else { return nil }
        // A numbered line that is not one of the known options needs a highlight somewhere or
        // the update/trust words around it; plain numbered prose (a list in an answer) is
        // filtered out by the end-of-screen check in `detect`.
        return (label, highlighted, hotkey)
    }

    private static func role(of label: String) -> Option.Role {
        if label.hasPrefix("skip") { return .skip }
        if label.hasPrefix("yes") || label.hasPrefix("trust and continue") || label.hasPrefix("trust all")
            || label.hasPrefix("trust this workspace") {
            return .accept
        }
        if label.hasPrefix("no,") || label == "quit" || label == "open restricted"
            || label.hasPrefix("continue without trusting") {
            return .decline
        }
        return .other
    }

    private static func title(for kind: Kind) -> String {
        switch kind {
        case .folderTrust: return "Agent 在询问是否信任这个文件夹"
        case .hooksReview: return "Agent 有新的或改过的 hooks 等待审查"
        case .updateAvailable: return "Agent 有可用的更新"
        case .sessionPaused: return "Agent 暂停了这个会话"
        case .choiceDialog: return "Agent 在等你选择"
        case .permission: return "Agent 请求你的授权"
        }
    }

    /// The question and what the agent says about it: from a few lines above the phrase (the
    /// heading, "Folder access" / "Accessing workspace:") down to the options.
    private static func promptText(lines: [String], phraseLine: Int, firstOption: Int) -> String {
        let start = headingStart(lines: lines, phraseLine: phraseLine)
        var out: [String] = []
        for line in lines[start..<max(start, firstOption)] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isRule(trimmed) { continue }
            if trimmed.isEmpty {
                if let last = out.last, !last.isEmpty { out.append("") }
                continue
            }
            out.append(trimmed)
        }
        while out.last?.isEmpty == true { out.removeLast() }
        while out.first?.isEmpty == true { out.removeFirst() }
        return out.prefix(12).joined(separator: "\n")
    }

    /// The first line of what an interstitial says: a few lines above its phrase, up to a rule or
    /// two blank lines.
    private static func headingStart(lines: [String], phraseLine: Int) -> Int {
        var start = phraseLine
        var blanks = 0
        while start > 0, phraseLine - start < 6 {
            let above = lines[start - 1].trimmingCharacters(in: .whitespaces)
            if above.isEmpty {
                blanks += 1
                if blanks > 1 { break }
            } else if above.allSatisfy({ "─━═-_▔▁".contains($0) }) {
                break
            }
            start -= 1
        }
        return start
    }

    // MARK: - Waiting for an agent to take a prompt

    /// The agent's input is on screen: the footers Codex, TRAE and Claude Code draw under their
    /// composer, or a turn already running.
    public static func looksReadyForInput(_ plain: String) -> Bool {
        let tail = plain.split(separator: "\n").suffix(12).joined(separator: "\n").lowercased()
        let markers = [
            "? for shortcuts", "shift+tab to cycle", "ask codex to do anything", "esc to interrupt",
            "context left", "% context", "for agents",
        ]
        return markers.contains { tail.contains($0) }
    }

    /// Claude Code's input box is on screen: a prompt line (`❯`, or `>` before 2.1) between two
    /// rules near the end of the screen, whatever its footer shows (a status line can take the
    /// place of "? for shortcuts").
    public static func showsClaudeInputBox(_ plain: String) -> Bool {
        showsRuledInputBox(plain, prompts: ["❯", ">"])
    }

    /// Codex's or TRAE's composer is on screen: its `›` prompt line between two rules near the end
    /// of the screen (`DeckTerminalInputBox` reads the same box), whatever its footer shows.
    public static func showsCodexInputBox(_ plain: String) -> Bool {
        showsRuledInputBox(plain, prompts: ["›"])
    }

    private static func showsRuledInputBox(_ plain: String, prompts: [String]) -> Bool {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false).suffix(16).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        func longRule(_ line: String) -> Bool { line.count >= 8 && isRule(line) }
        for index in lines.indices.dropFirst() where prompts.contains(where: { lines[index].hasPrefix($0) }) {
            guard longRule(lines[index - 1]) else { continue }
            if lines[(index + 1)...].prefix(DeckTerminalInputBox.maxRows).contains(where: longRule) { return true }
        }
        return false
    }

    public enum LaunchOutcome: Equatable, Sendable {
        /// The agent takes input now.
        case ready
        /// Still waiting on the user after the time allowed.
        case needsUser(DeckAgentInterstitial)
        /// The agent quit (a declined trust prompt): its shell is in front.
        case exited
        /// Neither ready nor a known screen in the time allowed.
        case timedOut
    }

    /// The terminal of an agent Deck has just started, as `waitForInput` needs it.
    public struct LaunchProbe: Sendable {
        public var screen: @Sendable () async -> String
        /// True when a shell (not the agent) is the terminal's foreground program; nil: unknown.
        public var shellInFront: @Sendable () async -> Bool?
        public var keys: @Sendable ([String]) async throws -> Void

        public init(
            screen: @escaping @Sendable () async -> String,
            shellInFront: @escaping @Sendable () async -> Bool?,
            keys: @escaping @Sendable ([String]) async throws -> Void
        ) {
            self.screen = screen
            self.shellInFront = shellInFront
            self.keys = keys
        }
    }

    /// An agent whose own input Deck can see on its screen: it is ready for a typed prompt only
    /// once that shows (`waitForInput`'s `ownInput`).
    public enum OwnInput: Equatable, Sendable {
        case claudeCode
        case codex

        func showsInputBox(_ plain: String) -> Bool {
            switch self {
            case .claudeCode: return DeckAgentInterstitial.showsClaudeInputBox(plain)
            case .codex: return DeckAgentInterstitial.showsCodexInputBox(plain)
            }
        }
    }

    /// Waits until a just-started agent takes a prompt. An update screen is skipped ("Skip":
    /// asked again next start; the update itself is the user's to run). Trust and hooks screens
    /// are the user's: `waitingForUser` is told once, and the wait goes on up to `userTimeout`
    /// while the user answers them (in Deck's card or the terminal). A trust screen the server
    /// answers (`agent.launch`'s `trust_folder`) is the user's only once it has stood for
    /// `trustAnswerTime`.
    ///
    /// An agent Deck knows no input of is taken as ready once its screen has been still for a
    /// while (`genericReadyAfter`). `ownInput` (`claudeCode`: `.claudeCode`): an agent whose input
    /// Deck knows, ready only once it shows (a footer, or its input box on two polls in a row):
    /// Claude Code and Codex/TRAE. Their start can be still for seconds while they are busy
    /// (SessionStart hooks and plugins; the hosted app-server starting, MCP servers), and a
    /// prompt typed then reached them in one read with its Enter, which they take as a new line
    /// in the box (Claude Code 2.1.348; Codex's paste-burst rule).
    public static func waitForInput(
        probe: LaunchProbe,
        pollInterval: TimeInterval = 0.25,
        timeout: TimeInterval = 20,
        userTimeout: TimeInterval = 600,
        genericReadyAfter: TimeInterval = 4,
        claudeCode: Bool = false,
        ownInput: OwnInput? = nil,
        trustAnswerTime: TimeInterval = 0,
        now: @escaping @Sendable () -> Date = Date.init,
        skippedUpdate: @escaping @Sendable () async -> Void = {},
        waitingForUser: @escaping @Sendable (DeckAgentInterstitial) async -> Void = { _ in }
    ) async -> LaunchOutcome {
        let start = now()
        var deadline = start.addingTimeInterval(timeout)
        var skipped = false
        var told = false
        var lastGate: DeckAgentInterstitial?
        var sawAgent = false
        var previous = ""
        var stable = 0
        var boxSeen = false
        var trustAskedSince: Date?
        while now() < deadline {
            if Task.isCancelled { return .timedOut }
            let screen = await probe.screen()
            let shell = await probe.shellInFront()
            if shell == false { sawAgent = true }
            if let gate = detect(screen) {
                lastGate = gate
                stable = 0
                if gate.kind == .updateAvailable, !skipped, let skip = gate.skipUpdateIndex,
                   let keys = gate.keys(toChoose: skip) {
                    skipped = true
                    try? await probe.keys(keys)
                    await skippedUpdate()
                } else if gate.kind == .folderTrust,
                          now().timeIntervalSince(trustAskedSince ?? now()) < trustAnswerTime {
                    if trustAskedSince == nil {
                        trustAskedSince = now()
                        deadline = max(deadline, now().addingTimeInterval(trustAnswerTime + timeout))
                    }
                } else if !told {
                    told = true
                    deadline = start.addingTimeInterval(max(timeout, userTimeout))
                    await waitingForUser(gate)
                }
            } else {
                if sawAgent, shell == true { return .exited }
                if looksReadyForInput(screen) { return .ready }
                if let own = ownInput ?? (claudeCode ? .claudeCode : nil) {
                    let box = shell != true && own.showsInputBox(screen)
                    if box && boxSeen { return .ready }
                    boxSeen = box
                } else {
                    let hasText = !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    stable = hasText && screen == previous ? stable + 1 : 0
                    if stable >= 2, shell != true, now().timeIntervalSince(start) >= genericReadyAfter {
                        return .ready
                    }
                }
            }
            previous = screen
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        if told, let lastGate { return .needsUser(lastGate) }
        return .timedOut
    }
}
