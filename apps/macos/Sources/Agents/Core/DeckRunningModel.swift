import Foundation

/// The model and reasoning effort an agent in a terminal tab actually runs, from what the agent
/// shows and writes, for the composer's model chip. Deck's own pick is only what it launched an
/// agent with; a tab started in the terminal, `/model` typed there, or the agent's own config
/// differ from it (QA 2026-12-07: a Codex tab running medium showed "Low", one running another
/// model showed GPT-6.2-Sol).
enum DeckRunningModel {
    /// The efforts Codex and TRAE name in their footer and config.
    static let effortWords: Set<String> = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    /// The speeds Codex names after the effort.
    static let codexSpeedWords: Set<String> = ["fast", "ultrafast", "flex"]

    /// Codex's (and TRAE's) footer under its input box: "GPT-6.2-Sol medium · ~/repo · …", the
    /// model's display name (or id) and the effort, as the TUI runs them now; a speed other than
    /// the standard one may follow ("… medium fast", `codex_speed.rs` reads it). Only below the
    /// last input line (`›`, TRAE's `❯`), so a conversation line is never taken for it.
    static func codexFooter(_ screen: String) -> (model: String, effort: String?)? {
        let lines = screen.components(separatedBy: "\n")
        // Codex draws its input line with `›`, TRAE with `❯`.
        guard let input = lines.lastIndex(where: {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("›") || line.hasPrefix("❯")
        }) else { return nil }
        for raw in lines[(input + 1)...] {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("─") else { continue }
            let first = (line.components(separatedBy: " · ").first ?? line).trimmingCharacters(in: .whitespaces)
            var words = first.split(separator: " ").map(String.init)
            if let speed = words.last?.lowercased(), codexSpeedWords.contains(speed) { words.removeLast() }
            guard let last = words.last, effortWords.contains(last.lowercased()), words.count >= 2 else { return nil }
            words.removeLast()
            return (words.joined(separator: " "), last.lowercased())
        }
        return nil
    }

    /// The approval modes Cursor names at the right of its footer.
    static let cursorApprovalModes = ["Run Everything", "Run in Sandbox", "Auto-review"]

    /// Cursor's footer under its prompt bar, as the server reads it too
    /// (`fugue-agents/src/screen/cursor.rs`):
    /// "Gemini 4 Neon 1M Extra High · MAX · 8.3%      Run Everything". The model as Cursor names
    /// it comes first, then MAX mode and the context in use when there are any, and at the right
    /// the approval mode. Only below the last prompt bar row ("→"), so a line of the conversation
    /// is never taken for it; nil while a menu or a question covers the footer.
    static func cursorFooter(_ screen: String) -> String? {
        // The footer is at the bottom of the screen: the last rows are enough.
        let lines = String(screen.suffix(6000)).components(separatedBy: "\n")
        guard let input = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("→") }) else { return nil }
        for raw in lines[(input + 1)...] {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            var namesMode = false
            for mode in cursorApprovalModes where line.hasSuffix(mode) {
                let head = line.dropLast(mode.count)
                guard head.hasSuffix("   ") else { continue }
                line = head.trimmingCharacters(in: .whitespaces)
                namesMode = true
            }
            let parts = line.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, !name.isEmpty, !name.hasPrefix("~"), !name.hasPrefix("/") else { continue }
            let rest = parts.dropFirst()
            // "MAX" and "8.3%" are all that follows a model's name.
            guard rest.allSatisfy({ $0 == "MAX" || isPercent($0) }), namesMode || !rest.isEmpty else { continue }
            return name
        }
        return nil
    }

    /// "8.3%", "12%".
    private static func isPercent(_ text: String) -> Bool {
        guard text.hasSuffix("%") else { return false }
        let number = text.dropLast()
        return !number.isEmpty && Double(number) != nil && number.allSatisfy { $0.isNumber || $0 == "." }
    }

    /// The list's entry for a model as Cursor's footer names it. The footer names the 1M-context
    /// variant of a model the list carries without it ("Gemini 4 Neon 1M Extra High" for
    /// "Gemini 4 Neon Extra High", seen 2026-12-18), so the name is also tried without "1M".
    static func cursorCatalogEntry(named name: String, in models: [DeckAppServerModel]) -> DeckAppServerModel? {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        if let exact = models.first(where: { same($0.displayName, name) || same($0.model, name) || same($0.id, name) }) {
            return exact
        }
        let plain = name.split(separator: " ").filter { $0.uppercased() != "1M" }.joined(separator: " ")
        guard plain != name, !plain.isEmpty else { return nil }
        return models.first { same($0.displayName, plain) }
    }

    // MARK: - Antigravity (agy)

    /// The reasoning level a word names (an agy model id's last part), as the launchers spell it
    /// (`--effort`): "XHigh", "Extra High" → `xhigh`. Nil for any other word.
    static func antigravityEffortID(_ word: String) -> String? {
        let key = String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
        switch key {
        case "none", "minimal", "low", "medium", "high", "max", "ultra": return key
        case "med": return "medium"
        case "xhigh", "extrahigh", "extra": return "xhigh"
        case "maximum": return "max"
        default: return nil
        }
    }

    /// An agy model id with its effort at the end (`gemini-4-neon-xhigh`, as agy logs it): the id
    /// without it and the effort. Nil for an id without one.
    static func antigravitySplitModelEffort(_ id: String) -> (model: String, effort: String)? {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        guard let dash = trimmed.lastIndex(of: "-") else { return nil }
        let base = String(trimmed[..<dash])
        let effort = trimmed[trimmed.index(after: dash)...].lowercased()
        guard !base.isEmpty, effortWords.contains(effort) else { return nil }
        return (base, effort)
    }

    /// The list's entry for a model as agy titles it ("Gemini Neon", its status line payload): the entry with
    /// that title (its effort left out: "Gemini Neon (High)"), else the one entry with the same
    /// words but a version number ("Gemini 4 Neon"), else the entry with that id.
    static func antigravityCatalogEntry(named name: String, in models: [DeckAppServerModel]) -> DeckAppServerModel? {
        func words(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespaces)
            if let open = t.lastIndex(where: { $0 == "(" || $0 == "[" }), t.hasSuffix(")") || t.hasSuffix("]"),
               antigravityEffortID(String(t[t.index(after: open)..<t.index(before: t.endIndex)])) != nil {
                t = String(t[..<open])
            }
            return t.lowercased().split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".")) }).joined(separator: " ")
        }
        func bare(_ s: String) -> String {
            s.split(separator: " ").filter { Double($0) == nil }.joined(separator: " ")
        }
        if let byID = models.first(where: { $0.model.caseInsensitiveCompare(name) == .orderedSame || $0.id.caseInsensitiveCompare(name) == .orderedSame }) {
            return byID
        }
        let wanted = words(name)
        guard !wanted.isEmpty else { return nil }
        var hits = models.filter { words($0.displayName) == wanted }
        if hits.isEmpty { hits = models.filter { bare(words($0.displayName)) == bare(wanted) } }
        return hits.count == 1 ? hits[0] : nil
    }

    /// The model and effort a new Codex / TRAE conversation starts with on this Mac: the top-level
    /// `model` and `model_reasoning_effort` of its `config.toml` (`$CODEX_HOME` for Codex).
    static func codexConfigDefaults(agent: DeckAgentPreset, homeDir: String = NSHomeDirectory(),
                                    environment: [String: String] = ProcessInfo.processInfo.environment) -> (model: String?, effort: String?) {
        let dir: String
        switch agent {
        case .codex: dir = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? homeDir + "/.codex"
        case .trae: dir = homeDir + "/.trae/cli"
        default: return (nil, nil)
        }
        guard let text = try? String(contentsOfFile: dir + "/config.toml", encoding: .utf8) else { return (nil, nil) }
        return configDefaults(toml: text)
    }

    /// The top-level `model` and `model_reasoning_effort` of a Codex `config.toml` (a profile or
    /// table further down does not count).
    static func configDefaults(toml: String) -> (model: String?, effort: String?) {
        var model: String?
        var effort: String?
        for raw in toml.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let hash = value.range(of: " #") { value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !value.isEmpty else { continue }
            if key == "model" { model = value }
            if key == "model_reasoning_effort" { effort = value.lowercased() }
        }
        return (model, effort)
    }
}
