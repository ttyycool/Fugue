import Darwin
import Foundation

// MARK: - Claude Code's `/goal`, from its session log

/// What Claude Code's session log says about its `/goal`. Claude Code logs a goal sparsely:
/// - `/goal <text>`: a user record `<command-name>/goal</command-name> … <command-args><text></command-args>`
///   and an attachment `{"type":"goal_status","condition":<text>,"met":false,"sentinel":true}`;
/// - each check-in: `{"type":"goal_status","condition":<text>,"met":false,"reason":…}`;
/// - when met: `{"type":"goal_status","condition":<text>,"met":true,…}`.
/// The `goal_status` payload comes as a record of its own or as an attachment record's
/// `attachment`. The newest of these records decides; the live screen line still decides whether
/// a goal shows and whether it is active or paused (`DeckGoalParser.merged`).
enum DeckClaudeGoal {
    enum Record: Equatable, Sendable {
        case goal(DeckGoalState)
        /// `/goal clear`.
        case cleared
    }

    /// Byte patterns a goal record's line holds; lines without one are never parsed. (Claude
    /// Code writes `/` as is; a JSON writer may escape it as `\/`.)
    static let needles: [[UInt8]] = [Array("goal_status".utf8), Array("goal</command-name>".utf8), Array(#"goal<\/command-name>"#.utf8)]

    /// What one log line says about the goal; nil when it says nothing (most lines, a `/goal`
    /// with no text, which only shows the goal, and a subagent's records).
    static func record(inLine line: Data) -> Record? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["isSidechain"] as? Bool != true else { return nil }
        let type = obj["type"] as? String
        let status: [String: Any]? = {
            if type == "goal_status" { return obj }
            if type == "attachment", let a = obj["attachment"] as? [String: Any], a["type"] as? String == "goal_status" { return a }
            return nil
        }()
        if let status {
            let condition = (status["condition"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !condition.isEmpty else { return nil }
            return .goal(DeckGoalState(objective: condition, status: status["met"] as? Bool == true ? .complete : .active))
        }
        guard type == "user", let message = obj["message"] as? [String: Any] else { return nil }
        let raw: String
        if let text = message["content"] as? String {
            raw = text
        } else if let blocks = message["content"] as? [[String: Any]] {
            raw = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else {
            return nil
        }
        // The command's own record starts with its tags; a prompt quoting them is not a command.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<command-"),
              let name = DeckLocalTrackAReader.taggedText("command-name", in: trimmed),
              name == "/goal" || name == "goal" else { return nil }
        let args = DeckLocalTrackAReader.taggedText("command-args", in: trimmed) ?? ""
        if args.isEmpty { return nil }
        if args.lowercased() == "clear" { return .cleared }
        return .goal(DeckGoalState(objective: args, status: .active))
    }

    /// The newest goal record among the whole lines in `bytes[range]` (each line ends before a
    /// newline or at `range.upperBound`; `range.lowerBound` starts a line).
    static func newestRecord(in bytes: UnsafeRawBufferPointer, range: Range<Int>) -> Record? {
        newestRecord(in: bytes, range: range, needles: needles, parse: { record(inLine: $0) })
    }

    /// The newest line of `bytes[range]` holding one of `needles` that `parse` makes a record of.
    static func newestRecord(
        in bytes: UnsafeRawBufferPointer, range: Range<Int>, needles: [[UInt8]], parse: (Data) -> Record?
    ) -> Record? {
        guard let base = bytes.baseAddress, !range.isEmpty else { return nil }
        // The lines holding a needle, by where they start.
        var starts = Set<Int>()
        for needle in needles {
            var from = range.lowerBound
            while from < range.upperBound {
                let found = needle.withUnsafeBytes { n in
                    memmem(base + from, range.upperBound - from, n.baseAddress, n.count)
                }
                guard let found else { break }
                let at = base.distance(to: UnsafeRawPointer(found))
                var start = at
                while start > range.lowerBound && bytes[start - 1] != 0x0A { start -= 1 }
                starts.insert(start)
                var end = at + needle.count
                while end < range.upperBound && bytes[end] != 0x0A { end += 1 }
                from = end
            }
        }
        for start in starts.sorted(by: >) {
            var end = start
            while end < range.upperBound && bytes[end] != 0x0A { end += 1 }
            if let record = parse(Data(bytes: base + start, count: end - start)) { return record }
        }
        return nil
    }
}

/// Codex's and TRAE's `/goal`, from the rollout: each change of the goal (set, paused, budget or
/// usage limits hit, achieved) is an `event_msg` whose payload is
/// `{"type":"thread_goal_updated","goal":{"objective":…,"status":"active"|"paused"|"complete"|…}}`,
/// the objective named every time.
enum DeckCodexGoal {
    static let needles: [[UInt8]] = [Array("thread_goal_updated".utf8)]

    static func record(inLine line: Data) -> DeckClaudeGoal.Record? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              payload["type"] as? String == "thread_goal_updated" else { return nil }
        guard let goal = payload["goal"] as? [String: Any] else { return .cleared }
        let objective = (goal["objective"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !objective.isEmpty else { return nil }
        let status: DeckGoalState.Status
        switch (goal["status"] as? String ?? "").lowercased() {
        case "complete", "completed": status = .complete
        case "paused", "blocked", "usagelimited", "usage_limited", "budgetlimited", "budget_limited": status = .paused
        default: status = .active
        }
        return .goal(DeckGoalState(objective: objective, status: status))
    }

    static func newestRecord(in bytes: UnsafeRawBufferPointer, range: Range<Int>) -> DeckClaudeGoal.Record? {
        DeckClaudeGoal.newestRecord(in: bytes, range: range, needles: needles, parse: { record(inLine: $0) })
    }
}

/// The newest goal record of each Claude Code log (or Codex / TRAE rollout, `codex`) Deck shows,
/// followed as the log grows.
///
/// A goal's records are sparse: one set days ago may lie hundreds of MB before the end of the
/// log. The first read scans back from the end in chunks and stops at the first goal record it
/// finds; later reads take only the whole lines appended since (`DeckLogAppend`), and nothing
/// at all while the log is unchanged. A log is first read only once its screen shows a goal
/// line, so the logs of conversations without a goal are never scanned. The log is scanned
/// again when it is another file, shorter, rewritten before where it was read to, or grew by
/// more than 8 MB at once.
final class DeckClaudeGoalScans: @unchecked Sendable {
    static let shared = DeckClaudeGoalScans()
    /// Codex's and TRAE's rollouts (`DeckCodexGoal`).
    static let codex = DeckClaudeGoalScans(newestRecord: { DeckCodexGoal.newestRecord(in: $0, range: $1) })
    static let maxEntries = 24
    /// How much a backward scan reads at a time; a test sets less.
    @TaskLocal static var chunkOverride: Int?
    static var chunkBytes: Int { chunkOverride ?? 1 << 20 }

    /// How the reads went (tests and measurements).
    struct Stats: Equatable {
        var unchanged = 0
        var appended = 0
        var whole = 0
        /// Bytes read by whole scans and appended reads.
        var bytesRead = 0
    }

    private struct Live {
        var stamp: DeckIncrementalLogs.FileStamp
        var position: DeckLogPosition
        var record: DeckClaudeGoal.Record?
    }

    private final class Entry {
        let lock = NSLock()
        var live: Live?
        var used: UInt64 = 0
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var statsStorage = Stats()
    var stats: Stats { lock.withLock { statsStorage } }

    /// The newest goal record among the whole lines of a byte range (`DeckClaudeGoal.newestRecord`).
    typealias RecordFinder = @Sendable (UnsafeRawBufferPointer, Range<Int>) -> DeckClaudeGoal.Record?
    private let newestRecord: RecordFinder

    init(newestRecord: @escaping RecordFinder = { DeckClaudeGoal.newestRecord(in: $0, range: $1) }) {
        self.newestRecord = newestRecord
    }

    func forget() { lock.withLock { entries.removeAll() } }

    /// The goal the newest goal record of the log at `url` leaves, before the screen is taken
    /// into account; nil when there is none, it was cleared, or the log was never read and the
    /// screen shows no goal (`screenShowsGoal`).
    func goal(_ url: URL, screenShowsGoal: Bool) -> DeckGoalState? {
        let entry: Entry? = lock.withLock {
            clock &+= 1
            guard let found = entries[url.path] ?? (screenShowsGoal ? Entry() : nil) else { return nil }
            found.used = clock
            entries[url.path] = found
            if entries.count > Self.maxEntries, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
                entries.removeValue(forKey: oldest)
            }
            return found
        }
        guard let entry else { return nil }
        let record: DeckClaudeGoal.Record? = entry.lock.withLock {
            guard let stamp = DeckIncrementalLogs.FileStamp(url) else {
                entry.live = nil
                return nil
            }
            if var live = entry.live {
                if live.stamp == stamp {
                    count { $0.unchanged += 1 }
                    return live.record
                }
                if let data = DeckLogAppend.read(url, after: live.position, stamp: stamp) {
                    let start = live.position.consumed
                    let (_, _, consumed) = DeckLogAppend.lines(data, start: start)
                    let wholeBytes = consumed - start
                    if let newer = data.withUnsafeBytes({ newestRecord($0, 0..<wholeBytes) }) {
                        live.record = newer
                    }
                    if consumed != start {
                        live.position.fingerprint = wholeBytes >= 64
                            ? data.subdata(in: (wholeBytes - 64)..<wholeBytes)
                            : DeckLogAppend.fingerprint(url, before: consumed)
                        live.position.consumed = consumed
                    }
                    live.stamp = stamp
                    entry.live = live
                    count { $0.appended += 1; $0.bytesRead += data.count }
                    return live.record
                }
            }
            let (record, live, read) = Self.scanBack(url, stamp: stamp, newestRecord: newestRecord)
            entry.live = live
            count { $0.whole += 1; $0.bytesRead += read }
            return record
        }
        if case .goal(let goal) = record { return goal }
        return nil
    }

    private func count(_ change: (inout Stats) -> Void) {
        lock.withLock { change(&statsStorage) }
    }

    /// The newest goal record among the log's whole lines, scanning back from the end in chunks;
    /// the state to follow the log from; the bytes read.
    private static func scanBack(
        _ url: URL, stamp: DeckIncrementalLogs.FileStamp, newestRecord: RecordFinder
    ) -> (DeckClaudeGoal.Record?, Live?, Int) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, nil, 0) }
        defer { try? handle.close() }
        let size = stamp.size
        var read = 0
        func bytes(_ start: Int, _ end: Int) -> Data {
            guard end > start, (try? handle.seek(toOffset: UInt64(start))) != nil else { return Data() }
            let data = (try? handle.read(upToCount: end - start)) ?? Data()
            read += data.count
            return data
        }
        // Where the last whole line ends: after it comes a line still being written.
        var consumed = 0
        var tailEnd = size
        var span = min(size, 64 * 1024)
        while tailEnd > 0 {
            let start = max(0, tailEnd - span)
            let data = bytes(start, tailEnd)
            guard data.count == tailEnd - start else { return (nil, nil, read) }
            if let newline = data.lastIndex(of: 0x0A) {
                consumed = start + (newline - data.startIndex) + 1
                break
            }
            tailEnd = start
            span = chunkBytes
        }
        // Whole lines, newest chunk first. A chunk starts after its first newline (the bytes
        // before it end a line that starts further back), so a line is always read whole.
        var record: DeckClaudeGoal.Record?
        var end = consumed
        var chunk = chunkBytes
        while end > 0 {
            let start = max(0, end - chunk)
            let data = bytes(start, end)
            guard data.count == end - start else { return (nil, nil, read) }
            var first = 0
            if start > 0 {
                // The chunk's last byte is the newline ending its last line: look before it.
                guard let newline = data.dropLast().firstIndex(of: 0x0A) else {
                    // One line longer than the chunk: read further back.
                    chunk *= 2
                    continue
                }
                first = newline - data.startIndex + 1
            }
            if let found = data.withUnsafeBytes({ newestRecord($0, first..<data.count) }) {
                record = found
                break
            }
            end = start + first
            chunk = chunkBytes
        }
        let live = Live(stamp: stamp, position: DeckLogPosition(stamp: stamp, consumed: consumed, url: url), record: record)
        return (record, live, read)
    }
}

extension DeckGoalParser {
    /// Claude Code's goal: the objective (and whether it was met) from its session log at
    /// `logPath`, refined by the live screen line as Cursor's is.
    static func claudeGoal(logPath: String, screen: String, scans: DeckClaudeGoalScans = .shared) -> DeckGoalState? {
        let logged = logPath.isEmpty
            ? nil
            : scans.goal(URL(fileURLWithPath: logPath), screenShowsGoal: parseScreenBanner(screen) != nil)
        return merged(logged, screen: screen, unknownObjective: "")
    }

    /// Codex's or TRAE's goal: the objective and status from the rollout at `rolloutPath`
    /// (`DeckCodexGoal`), refined by the live screen line. The rollout is first read only once
    /// the screen shows a goal line, as Claude Code's log is.
    static func codexGoal(rolloutPath: String, screen: String, scans: DeckClaudeGoalScans = .codex) -> DeckGoalState? {
        let logged = rolloutPath.isEmpty
            ? nil
            : scans.goal(URL(fileURLWithPath: rolloutPath), screenShowsGoal: parseScreenBanner(screen) != nil)
        return merged(logged, screen: screen, unknownObjective: "")
    }
}
