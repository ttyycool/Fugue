import Foundation

/// A single historical match found outside the active alternate-screen viewport
/// (either captured from earlier alt-screen frames or read from an AI coding agent's
/// persisted session transcript).
struct TerminalHistoryMatch: Identifiable, Equatable {
    enum Source: Equatable {
        case agentTranscript(String)
        case altScreenCapture

        var badgeTitle: String {
            switch self {
            case .agentTranscript(let name): return name
            case .altScreenCapture: return L("Screen History")
            }
        }
    }

    let id: Int
    let lineIndex: Int
    let text: String
    let contextBefore: String?
    let contextAfter: String?
    let source: Source
}

/// Captures text that scrolls off or gets redrawn away inside Alternate Screen TUIs
/// (such as Claude Code, Codex, TRAE, vim, less, or tmux), where standard
/// VT terminals keep zero scrollback.
final class AltScreenHistoryRecorder {
    private(set) var lines: [String] = []
    private var lastViewportLines: [String] = []
    private var recentDedupWindow: [String] = []
    private var recentDedupSet: Set<String> = []

    let maxLines: Int
    private let dedupWindowSize: Int

    init(maxLines: Int = 8_000, dedupWindowSize: Int = 160) {
        self.maxLines = max(100, maxLines)
        self.dedupWindowSize = max(16, dedupWindowSize)
    }

    func reset() {
        lines.removeAll(keepingCapacity: false)
        lastViewportLines.removeAll(keepingCapacity: false)
        recentDedupWindow.removeAll(keepingCapacity: false)
        recentDedupSet.removeAll(keepingCapacity: false)
    }

    /// Normalizes raw viewport text into trimmed lines (dropping trailing empty lines).
    static func normalizedLines(from viewportText: String) -> [String] {
        var rows = viewportText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var s = String(line)
                while let last = s.last, last == " " || last == "\t" {
                    s.removeLast()
                }
                return s
            }
        while let last = rows.last, last.isEmpty {
            rows.removeLast()
        }
        return rows
    }

    /// Filters out pure divider / box-drawing / blank chrome rows that add noise to history search.
    static func isNoiseLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        var hasContentScalar = false
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            // Box drawing (2500..257F), block elements (2580..259F), braille spinners (2800..28FF)
            let isBoxOrSpinner = (v >= 0x2500 && v <= 0x259F) || (v >= 0x2800 && v <= 0x28FF)
            let isAsciiRule = scalar == "-" || scalar == "_" || scalar == "=" || scalar == "─" || scalar == "━" || scalar == "│"
            if !isBoxOrSpinner && !isAsciiRule && !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                hasContentScalar = true
                break
            }
        }
        return !hasContentScalar
    }

    /// Records the latest alternate-screen viewport frame and stitches any lines that
    /// scrolled off or were replaced into chronological `lines` history.
    func recordSnapshot(viewportText: String) {
        let current = Self.normalizedLines(from: viewportText)
        guard !current.isEmpty else { return }
        if lastViewportLines.isEmpty {
            lastViewportLines = current
            return
        }
        if current == lastViewportLines { return }

        let previous = lastViewportLines
        lastViewportLines = current

        // Strip common fixed header/footer chrome lines (status bars, composer prompts)
        // so scroll-overlap matching focuses on the scrolling content region.
        var topCommon = 0
        let minCount = min(previous.count, current.count)
        while topCommon < minCount && topCommon < 6 && previous[topCommon] == current[topCommon] {
            topCommon += 1
        }
        var bottomCommon = 0
        while bottomCommon < (minCount - topCommon) && bottomCommon < 8
            && previous[previous.count - 1 - bottomCommon] == current[current.count - 1 - bottomCommon] {
            bottomCommon += 1
        }

        let prevCore = Array(previous[topCommon..<(previous.count - bottomCommon)])
        let currCore = Array(current[topCommon..<(current.count - bottomCommon)])
        guard !prevCore.isEmpty else { return }

        // Detect scroll-down overlap: find the largest suffix of `prevCore` that equals a prefix of `currCore`.
        var overlap = 0
        let maxShift = min(prevCore.count, currCore.count)
        if maxShift > 0 {
            for candidate in stride(from: maxShift, through: 1, by: -1) {
                if prevCore[(prevCore.count - candidate)...].elementsEqual(currCore[..<candidate]) {
                    overlap = candidate
                    break
                }
            }
        }

        if overlap > 0 && overlap < prevCore.count {
            // Lines `0..<(prevCore.count - overlap)` scrolled off the top!
            let shiftedOut = prevCore[..<(prevCore.count - overlap)]
            for line in shiftedOut {
                appendIfUseful(line)
            }
            return
        }

        // Full-page jump / redraw (e.g. `less` PageDown, `vim` jump, tmux window switch):
        // persist any meaningful lines from `prevCore` that are no longer visible in `currCore`.
        let currSet = Set(currCore)
        for line in prevCore where !currSet.contains(line) {
            appendIfUseful(line)
        }
    }

    /// Commits the last seen viewport lines into history (e.g. right before leaving alt-screen).
    func flushCurrentViewportToHistory() {
        guard !lastViewportLines.isEmpty else { return }
        for line in lastViewportLines {
            appendIfUseful(line)
        }
        lastViewportLines.removeAll(keepingCapacity: true)
    }

    private func appendIfUseful(_ line: String) {
        guard !Self.isNoiseLine(line) else { return }
        let key = line.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !recentDedupSet.contains(key) else { return }
        lines.append(line)
        recentDedupWindow.append(key)
        recentDedupSet.insert(key)
        if recentDedupWindow.count > dedupWindowSize {
            let evicted = recentDedupWindow.removeFirst()
            if !recentDedupWindow.contains(evicted) {
                recentDedupSet.remove(evicted)
            }
        }
        if lines.count > maxLines {
            let overflow = lines.count - maxLines
            lines.removeFirst(overflow)
        }
    }
}

/// Searches off-screen alternate-screen history and optional AI agent transcripts,
/// excluding lines currently visible in the live viewport and ordering matches newest-first.
enum AltScreenHistorySearcher {
    struct Result: Equatable {
        let matches: [TerminalHistoryMatch]
        let totalCount: Int
    }

    static func search(
        query: String,
        currentViewportText: String,
        capturedLines: [String],
        transcriptLines: [String] = [],
        transcriptAgentName: String? = nil,
        limit: Int = 200
    ) -> Result {
        let needle = query.trimmingCharacters(in: .newlines)
        guard !needle.isEmpty else { return Result(matches: [], totalCount: 0) }

        let viewportNormalized = Set(
            AltScreenHistoryRecorder.normalizedLines(from: currentViewportText)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )

        var matches: [TerminalHistoryMatch] = []
        var total = 0
        var seenKeys = Set<String>()
        var nextID = 0

        func collect(from sourceLines: [String], source: TerminalHistoryMatch.Source) {
            guard !sourceLines.isEmpty else { return }
            // Walk newest -> oldest to match Ghostty scrollback search order (0 = newest).
            for idx in stride(from: sourceLines.count - 1, through: 0, by: -1) {
                let raw = sourceLines[idx]
                guard raw.localizedCaseInsensitiveContains(needle) else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                // Skip lines currently visible on screen (already highlighted by Ghostty VT).
                if viewportNormalized.contains(trimmed) { continue }
                if !seenKeys.insert(trimmed).inserted { continue }
                total += 1
                if matches.count < limit {
                    let before = nearestNonEmptyLine(in: sourceLines, from: idx - 1, step: -1)
                    let after = nearestNonEmptyLine(in: sourceLines, from: idx + 1, step: 1)
                    matches.append(
                        TerminalHistoryMatch(
                            id: nextID,
                            lineIndex: idx,
                            text: trimmed,
                            contextBefore: before,
                            contextAfter: after,
                            source: source
                        )
                    )
                    nextID += 1
                }
            }
        }

        // Prefer structured agent transcript first (complete conversation history even from prior sessions),
        // then append any additional off-screen lines captured from the live alt-screen.
        if !transcriptLines.isEmpty {
            let label = transcriptAgentName ?? L("Transcript")
            collect(from: transcriptLines, source: .agentTranscript(label))
        }
        collect(from: capturedLines, source: .altScreenCapture)

        return Result(matches: matches, totalCount: total)
    }

    private static func nearestNonEmptyLine(in lines: [String], from start: Int, step: Int) -> String? {
        var idx = start
        var checked = 0
        while idx >= 0 && idx < lines.count && checked < 3 {
            let candidate = lines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && !AltScreenHistoryRecorder.isNoiseLine(candidate) {
                return candidate
            }
            idx += step
            checked += 1
        }
        return nil
    }
}
