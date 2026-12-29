import Foundation

/// Which prompts Deck typed into a terminal tab its agent has written to the conversation, and
/// as which turn.
///
/// The agent does not log a prompt exactly as Deck typed it: Claude Code names a pasted image
/// "[Image #9]" in front of the text (Deck's bubble shows the image itself, or "[图片]" before
/// be4a0bc), the reader cuts a long prompt at 4000 characters, a terminal screen shows a long
/// paste as "[Pasted text #1 +39 lines]", and Claude Code joins prompts queued together into
/// one message. Counting new user turns alone went wrong as soon as one prompt never arrived (a
/// prompt lost while `/model` was being typed, live 2026-12-08): every later prompt waited for
/// one turn more than would come and showed "排队中" for ten minutes, the delivered one twice.
///
/// So a prompt is matched to a turn by content first (`strongMatch`), and the agent's queue is
/// first in, first out: once a later prompt is written, those sent before it are written too, or
/// were lost; either way they are no longer waiting. A new turn that matches no prompt (its text
/// changed in a way not foreseen here) delivers the most recent prompt it can be, so a prompt
/// the agent took up never stays "排队中".
enum DeckPendingPromptMatch {
    struct Result: Equatable {
        /// The prompts still waiting, in the order they were sent.
        var waiting: [DeckPendingPrompt]
        /// Prompt id -> the turn that is its delivery. A prompt that is no longer waiting
        /// because a later one was delivered has no turn here.
        var turnByPrompt: [String: String]
    }

    /// `prompts` in the order they were sent, against the turns of the conversation they went to.
    static func match(_ prompts: [DeckPendingPrompt], turns: [DeckTranscriptTurn]) -> Result {
        guard !prompts.isEmpty else { return Result(waiting: [], turnByPrompt: [:]) }
        // A turn is a prompt's only when it is new since the prompt was sent: not one of the
        // turns the conversation had then. Slash commands are never pending prompts.
        let candidates = turns.filter { turn in
            (turn.kind == .user || turn.kind == .command) && !turn.text.hasPrefix("/")
                && !turn.id.hasPrefix("deck-pending-")
                && !turn.id.hasPrefix(DeckPendingPrompt.terminalQueuedIDPrefix)
                && prompts.contains { !$0.knownTurnIDs.contains(turn.id) }
        }
        guard !candidates.isEmpty else { return Result(waiting: prompts, turnByPrompt: [:]) }

        let keys = prompts.map { Key(text: $0.text, images: $0.images.count, hashes: Set($0.images.map(\.hash))) }
        var done = [Bool](repeating: false, count: prompts.count)
        var turnByPrompt: [String: String] = [:]
        var claimed = Set<String>()

        func deliver(_ index: Int, by turn: DeckTranscriptTurn) {
            claimed.insert(turn.id)
            turnByPrompt[prompts[index].id] = turn.id
            for earlier in 0...index { done[earlier] = true }
        }

        // The turns whose content is a prompt's. With the same text sent twice (a prompt resent
        // because the first never arrived), the turn is the later one's.
        for turn in candidates {
            let open = prompts.indices.filter { !done[$0] && !prompts[$0].knownTurnIDs.contains(turn.id) }
            guard !open.isEmpty else { continue }
            let target = TurnKey(turn)
            var best: (index: Int, exact: Bool)?
            for index in open {
                guard let exact = strongMatch(keys[index], target) else { continue }
                if best == nil || exact || !best!.exact { best = (index, exact) }
            }
            if let best { deliver(best.index, by: turn) }
        }

        // A new turn that is no prompt's by content: the most recent prompt it can be (the same
        // with or without images) took it up.
        for turn in candidates where !claimed.contains(turn.id) {
            let target = TurnKey(turn)
            let open = prompts.indices.filter {
                !done[$0] && !prompts[$0].knownTurnIDs.contains(turn.id) && (keys[$0].images > 0) == (target.images > 0)
            }
            if let index = open.last { deliver(index, by: turn) }
        }

        return Result(waiting: prompts.indices.filter { !done[$0] }.map { prompts[$0] }, turnByPrompt: turnByPrompt)
    }

    /// The first of `turns` with the content of `prompt` (the same text, images, or one
    /// containing the other), nil when none has.
    static func turnWithContent(of prompt: DeckPendingPrompt, in turns: [DeckTranscriptTurn]) -> String? {
        let key = Key(text: prompt.text, images: prompt.images.count, hashes: Set(prompt.images.map(\.hash)))
        return turns.first { strongMatch(key, TurnKey($0)) != nil }?.id
    }

    // MARK: Content

    private struct Key {
        let normalized: String
        let images: Int
        let hashes: Set<String>

        init(text: String, images: Int, hashes: Set<String>) {
            normalized = DeckPendingPromptMatch.normalize(text)
            // Deck's own bubble text before be4a0bc named its images ("[图片]").
            self.images = max(images, DeckTurnImages.placeholderCount(in: text))
            self.hashes = hashes
        }
    }

    private struct TurnKey {
        let raw: String
        let normalized: String
        let images: Int
        let hashes: Set<String>

        init(_ turn: DeckTranscriptTurn) {
            raw = turn.text
            normalized = DeckPendingPromptMatch.normalize(turn.text)
            images = max(turn.images.count, DeckTurnImages.placeholderCount(in: turn.text))
            hashes = Set(turn.images.map(\.hash))
        }
    }

    /// nil: not this prompt's turn; true: the same prompt; false: it contains the prompt, or the
    /// prompt contains it (a weaker match, chosen only when no prompt is the same).
    private static func strongMatch(_ prompt: Key, _ turn: TurnKey) -> Bool? {
        // An image the agent kept byte for byte (Codex) is the same image.
        if !prompt.hashes.isEmpty, !prompt.hashes.isDisjoint(with: turn.hashes) { return true }
        let p = prompt.normalized, t = turn.normalized
        if p.isEmpty || t.isEmpty {
            // Only images: the turn is the prompt's when it has images too and no text either.
            return (p.isEmpty && t.isEmpty && prompt.images > 0 && turn.images > 0) ? true : nil
        }
        if p == t { return true }
        if t.contains(pasteMark) { return pasteSegmentsMatch(t, p) ? true : nil }
        // The reader cut a long prompt (a line saying so, or "…" from a host's server).
        if let kept = DeckLocalTrackAReader.keptHead(ofCutMessage: turn.raw)
            ?? (turn.raw.hasSuffix("…") ? String(turn.raw.dropLast()) : nil) {
            let head = normalize(kept)
            if head.count >= 32, p.hasPrefix(head) { return true }
        }
        // Prompts queued together, joined into one message; or a prompt the agent wrapped.
        if p.count >= 4 ? t.contains(p) : turn.raw.split(whereSeparator: \.isNewline).contains(where: { normalize(String($0)) == p }) { return false }
        // The agent left something of the prompt out.
        if t.count * 10 >= p.count * 6, p.contains(t) { return false }
        return nil
    }

    /// The text without what agents and Deck write differently: image placeholders, compatibility
    /// forms (full-width letters, NFKC) and all whitespace (line breaks, indentation, the space
    /// after a placeholder). A screen's "[Pasted text #1 +39 lines]" becomes `pasteMark`.
    static func normalize(_ text: String) -> String {
        var s = text.precomposedStringWithCompatibilityMapping
        if s.contains("[") {
            let range = NSRange(location: 0, length: (s as NSString).length)
            s = pastePlaceholder.stringByReplacingMatches(in: s, range: range, withTemplate: pasteMark)
            let range2 = NSRange(location: 0, length: (s as NSString).length)
            s = imagePlaceholder.stringByReplacingMatches(in: s, range: range2, withTemplate: "")
        }
        s.unicodeScalars.removeAll { CharacterSet.whitespacesAndNewlines.contains($0) || $0 == "\u{200B}" }
        return s
    }

    private static let pasteMark = "\u{1}"

    private static let imagePlaceholder = try! NSRegularExpression(
        pattern: #"\[Image #?\d+\]|\[Image: source: [^\]]*\]|\[image [^\]]*\]|\[图片\]|\[图\d+\]"#,
        options: [.caseInsensitive]
    )

    private static let pastePlaceholder = try! NSRegularExpression(
        pattern: #"\[Pasted (?:text|content) #?\d+[^\]]*\]"#,
        options: [.caseInsensitive]
    )

    /// A turn read from the screen, with the long paste collapsed: the prompt begins with what
    /// is before the mark, ends with what is after it, and has the parts between in order.
    private static func pasteSegmentsMatch(_ turn: String, _ prompt: String) -> Bool {
        let parts = turn.components(separatedBy: pasteMark)
        guard let first = parts.first, let last = parts.last, prompt.hasPrefix(first), prompt.hasSuffix(last) else { return false }
        var rest = Substring(prompt.dropFirst(first.count))
        for part in parts.dropFirst() where !part.isEmpty {
            guard let found = rest.range(of: part) else { return false }
            rest = rest[found.upperBound...]
        }
        return prompt.count >= first.count + last.count
    }
}
