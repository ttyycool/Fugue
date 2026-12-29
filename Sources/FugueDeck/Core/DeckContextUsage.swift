import Foundation

/// The context meter for agents running in terminal tabs, read from each agent's own records.
/// Codex app-server threads get it from `thread/tokenUsage/updated` instead.
///
/// - Claude Code: the newest reply's usage in its log (`claudeContextUsage`).
/// - Codex, TRAE: the newest `token_count` event in the rollout log, which names the window.
/// - Antigravity (agy): the newest planner step's `input_tokens` and `cache_read_tokens`.
/// - Cursor (whose CLI calls itself "Grok Build") has no meter here.
extension DeckLocalTrackAReader {
    /// The meter for a terminal tab's agent, from the transcript Deck just read for it.
    public static func contextUsage(
        transcript: DeckStructuredTranscript
    ) -> DeckTokenUsageSnapshot? {
        let url = transcript.source_path.map { URL(fileURLWithPath: $0) }
        switch transcript.source {
        case "track_a_claude": return url.flatMap(claudeContextUsage(at:))
        case "track_a_codex": return url.flatMap(codexContextUsage(at:))
        case "track_a_antigravity": return url.flatMap(antigravityContextUsage(at:))
        default: return nil
        }
    }

    /// Whether `contextUsage` can say anything for this transcript (so an empty answer clears
    /// an old meter instead of leaving it).
    public static func readsContextUsage(_ transcript: DeckStructuredTranscript) -> Bool {
        ["track_a_claude", "track_a_codex", "track_a_antigravity"].contains(transcript.source)
    }

    /// The last `span` bytes of a log, newest line first.
    static func tailLines(of url: URL, span: UInt64 = 2 << 20) -> [Substring] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > span ? size - span : 0)
        guard let data = try? handle.readToEnd() else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
    }

    /// Scans the end of `url` in progressively larger windows (64 KiB -> 256 KiB -> 2 MiB) so
    /// the common case (recent usage record near EOF) reads 32x less data than a fixed 2 MiB read,
    /// while preserving exact line boundaries even for lines straddling window edges.
    static func scanTailProgressively<T>(of url: URL, match: (Substring) -> T?) -> T? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return nil }
        let windows: [UInt64] = [64 << 10, 256 << 10, 2 << 20]
        var uncheckedEnd: UInt64 = size
        for span in windows {
            let start = size > span ? size - span : 0
            let readLen = Int(uncheckedEnd - start)
            if readLen <= 0 { break }
            try? handle.seek(toOffset: start)
            guard let data = try? handle.read(upToCount: readLen), !data.isEmpty else { break }
            let sliceData: Data
            let nextEnd: UInt64
            if start > 0, let firstNL = data.firstIndex(of: 0x0A) {
                // Skip the partial line before the first newline; include it in the next wider window.
                let afterNL = data.index(after: firstNL)
                sliceData = data[afterNL...]
                nextEnd = start + UInt64(afterNL - data.startIndex)
            } else if start > 0 {
                // Single line spans the whole window: widen to the next window without advancing uncheckedEnd.
                continue
            } else {
                sliceData = data
                nextEnd = 0
            }
            let text = String(decoding: sliceData, as: UTF8.self)
            for line in text.split(separator: "\n").reversed() {
                if let found = match(line) {
                    return found
                }
            }
            uncheckedEnd = nextEnd
            if start == 0 || uncheckedEnd == 0 { break }
        }
        return nil
    }

    public static func codexContextUsage(at url: URL) -> DeckTokenUsageSnapshot? {
        contextUsageCache.value(parser: "codex", url: url) {
            DeckUsageScans.shared.usage(parser: "codex", url: url) { line -> DeckTokenUsageSnapshot? in
                guard line.contains("\"token_count\""),
                      let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any],
                      payload["type"] as? String == "token_count",
                      let info = payload["info"] as? [String: Any],
                      let last = info["last_token_usage"] as? [String: Any] else { return nil }
                let input = last["input_tokens"] as? Int ?? 0
                let output = last["output_tokens"] as? Int ?? 0
                let total = last["total_tokens"] as? Int ?? (input + output)
                guard total > 0 else { return nil }
                return DeckTokenUsageSnapshot(
                    usedTokens: total,
                    maxTokens: info["model_context_window"] as? Int,
                    inputTokens: input,
                    cachedInputTokens: last["cached_input_tokens"] as? Int ?? 0,
                    outputTokens: output,
                    reasoningOutputTokens: last["reasoning_output_tokens"] as? Int ?? 0
                )
            }
        }
    }

    public static func antigravityContextUsage(at url: URL) -> DeckTokenUsageSnapshot? {
        contextUsageCache.value(parser: "agy", url: url) {
            DeckUsageScans.shared.usage(parser: "agy", url: url) { line -> DeckTokenUsageSnapshot? in
                guard line.contains("\"input_tokens\""),
                      let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let input = obj["input_tokens"] as? Int, input > 0 else { return nil }
                let output = obj["output_tokens"] as? Int ?? 0
                // What the model was given: the new input and what it read from the cache (most
                // of a long conversation: 3.5k + 355k, where input + output said 4k).
                let cached = obj["cache_read_tokens"] as? Int ?? 0
                let used = input + cached
                return DeckTokenUsageSnapshot(
                    usedTokens: used,
                    maxTokens: contextWindow(forModel: obj["model"] as? String ?? "", used: used),
                    inputTokens: input,
                    cachedInputTokens: cached,
                    outputTokens: output
                )
            }
        }
    }

    /// A window for logs that do not name one: Claude by its family, Gemini 1M, else unknown
    /// (the meter then shows the token count without a percentage).
    static func contextWindow(forModel model: String, used: Int) -> Int? {
        let id = model.lowercased()
        if id.contains("claude") { return claudeContextWindow(model: id, used: used) }
        if id.contains("gemini") { return 1_000_000 }
        return nil
    }
}
