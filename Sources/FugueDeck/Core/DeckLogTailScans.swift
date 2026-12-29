import Darwin
import Foundation

// MARK: - What was appended to a log

/// Where a log was read to: the next read takes only what was appended after it.
struct DeckLogPosition: Sendable {
    var dev: Int32
    var ino: UInt64
    /// Where the last whole line read ends; a line still being written starts here.
    var consumed: Int
    /// Up to 64 bytes before `consumed`, to tell a log rewritten in place.
    var fingerprint: Data

    init(stamp: DeckIncrementalLogs.FileStamp, consumed: Int, url: URL) {
        dev = stamp.dev
        ino = stamp.ino
        self.consumed = consumed
        fingerprint = DeckLogAppend.fingerprint(url, before: consumed)
    }
}

/// The scans that follow a log's end (the pending Claude Code question, the context meter) read
/// only the bytes appended since their last read, as `DeckIncrementalLogs` does for the turns.
enum DeckLogAppend {
    /// More appended than this at once is read as before (the window whole).
    static let maxAppendedRead = 8 * 1024 * 1024

    /// The bytes after `position.consumed`; nil when the log is another file, shorter than where
    /// it was read to, rewritten before that point, or grew by more than `limit`.
    static func read(_ url: URL, after position: DeckLogPosition, stamp: DeckIncrementalLogs.FileStamp,
                     limit: Int = maxAppendedRead) -> Data? {
        guard stamp.dev == position.dev, stamp.ino == position.ino, stamp.size >= position.consumed,
              stamp.size - position.consumed <= limit,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        if !position.fingerprint.isEmpty {
            let start = position.consumed - position.fingerprint.count
            guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                  (try? handle.read(upToCount: position.fingerprint.count)) == position.fingerprint else { return nil }
        }
        guard (try? handle.seek(toOffset: UInt64(position.consumed))) != nil else { return nil }
        return (try? handle.readToEnd()) ?? Data()
    }

    static func fingerprint(_ url: URL, before offset: Int) -> Data {
        guard offset > 0, let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        let start = max(0, offset - 64)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return Data() }
        return (try? handle.read(upToCount: offset - start)) ?? Data()
    }

    /// The lines of `data`, which starts at file offset `start`: each whole line (its offset and
    /// its bytes' range in `data`, without the newline; empty lines left out), the bytes after
    /// the last newline (a line still being written; nil when there are none), and where the
    /// last whole line ends in the file.
    static func lines(_ data: Data, start: Int) -> (whole: [(offset: Int, range: Range<Int>)], rest: (offset: Int, range: Range<Int>)?, consumed: Int) {
        var whole: [(offset: Int, range: Range<Int>)] = []
        var lineStart = 0
        for newline in DeckLocalTrackAReader.positions(of: 0x0A, in: data) {
            if newline > lineStart { whole.append((start + lineStart, lineStart..<newline)) }
            lineStart = newline + 1
        }
        let rest = lineStart < data.count ? (start + lineStart, lineStart..<data.count) : nil
        return (whole, rest, start + lineStart)
    }
}

// MARK: - The question Claude Code waits on, and the end of its log

/// The end of each live Claude Code log the pending-question scan reads (`readTailLines`, 512 KB
/// of lines without their images): the question asked and not answered yet, and the lines
/// themselves when the background-work check needs them.
///
/// Deck read and folded the last 512 KB again whenever the log changed. Now each log keeps the
/// lines of that window (their starts and lengths; their text when asked for), the scan's state
/// after the last whole line (`DeckClaudeQuestion.QuestionFold`) and where it was read to. A read
/// folds only the appended whole lines; a last line still being written is folded into a copy.
/// The window drops lines from its start as the log grows, exactly as a read of the log's end
/// would: the question stands only while the record that asked it is still in it (see `fold`).
/// The log is read as before when it is another file, shorter, rewritten before where it was
/// read to, grew by more than 8 MB at once, or when the window would pass the 64 MB a read takes.
final class DeckClaudeTailScans: @unchecked Sendable {
    static let shared = DeckClaudeTailScans()
    static let maxEntries = 24

    /// The window's size in bytes of lines (512 KB); a test sets a smaller one.
    @TaskLocal static var windowOverride: Int?
    static var windowBytes: Int { windowOverride ?? 512 * 1024 }

    struct Result: Equatable, Sendable {
        var question: DeckClaudePendingQuestion?
        /// The window's lines, when asked for.
        var lines: [String]?
    }

    /// How each read went (tests and measurements).
    struct Stats: Equatable {
        var unchanged = 0
        var appended = 0
        var whole = 0
    }

    private struct Record {
        var offset: Int
        var kept: Int
        var line: String?
    }

    private struct Live {
        var stamp: DeckIncrementalLogs.FileStamp
        var position: DeckLogPosition
        /// The window's whole lines.
        var records: [Record]
        var keptTotal: Int
        /// The scan over every whole line read since the window was read whole.
        var fold: DeckClaudeQuestion.QuestionFold
        /// The records carry their text.
        var hasLines: Bool
        var partial: (record: Record, bytes: Int)?
        var result: Result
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

    func forget() { lock.withLock { entries.removeAll() } }

    /// The question pending at the end of the log at `url` (and the window's lines), as
    /// `DeckClaudeQuestion.pendingQuestion(inLogLines: readTailLines(url, 512 KB))` gives it.
    func read(_ url: URL, lines needsLines: Bool) -> Result {
        let entry: Entry = lock.withLock {
            clock &+= 1
            let found = entries[url.path] ?? Entry()
            found.used = clock
            entries[url.path] = found
            if entries.count > Self.maxEntries, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
                entries.removeValue(forKey: oldest)
            }
            return found
        }
        return entry.lock.withLock {
            guard let stamp = DeckIncrementalLogs.FileStamp(url) else {
                entry.live = nil
                count(\.whole)
                let lines = DeckLocalTrackAReader.readTail(at: url, maxBytes: Self.windowBytes, before: nil, quantum: nil).records.map(\.line)
                return Result(question: DeckClaudeQuestion.pendingQuestion(inLogLines: lines), lines: needsLines ? lines : nil)
            }
            if var live = entry.live, live.hasLines || !needsLines {
                if live.stamp == stamp {
                    count(\.unchanged)
                    return shown(live.result, needsLines)
                }
                if Self.advance(&live, url: url, stamp: stamp) {
                    entry.live = live
                    count(\.appended)
                    return shown(live.result, needsLines)
                }
            }
            count(\.whole)
            let (result, live) = Self.whole(url, stamp: stamp, withLines: needsLines)
            entry.live = live
            return shown(result, needsLines)
        }
    }

    private func count(_ kind: WritableKeyPath<Stats, Int>) {
        lock.withLock { statsStorage[keyPath: kind] += 1 }
    }

    private func shown(_ result: Result, _ needsLines: Bool) -> Result {
        Result(question: result.question, lines: needsLines ? result.lines : nil)
    }

    /// The window read as before; the state to go on from, unless the read stopped at its limit.
    private static func whole(_ url: URL, stamp: DeckIncrementalLogs.FileStamp, withLines: Bool) -> (Result, Live?) {
        let window = windowBytes
        let read = DeckLocalTrackAReader.readTail(at: url, maxBytes: window, before: nil, quantum: nil)
        let lines = read.records.map(\.line)
        let result = Result(question: DeckClaudeQuestion.pendingQuestion(inLogLines: lines), lines: lines)
        guard !read.capped else { return (result, nil) }
        // The state follows whole lines only: a line still being written is not counted (its
        // length, images not cut out yet, can still change).
        var wholeLines = read
        var partial: (record: Record, bytes: Int)?
        if read.lastIsPartial, let last = read.records.last {
            partial = (Record(offset: last.offset, kept: read.kept.last ?? 0, line: last.line), read.end - last.offset)
            wholeLines = DeckLocalTrackAReader.readTail(at: url, maxBytes: window, before: last.offset, quantum: nil)
            guard !wholeLines.capped else { return (result, nil) }
        }
        var fold = DeckClaudeQuestion.QuestionFold()
        var records: [Record] = []
        records.reserveCapacity(wholeLines.records.count)
        for (record, kept) in zip(wholeLines.records, wholeLines.kept) {
            DeckClaudeQuestion.fold(record.line, at: record.offset, into: &fold)
            records.append(Record(offset: record.offset, kept: kept, line: withLines ? record.line : nil))
        }
        let consumed = partial?.record.offset ?? read.end
        let live = Live(stamp: stamp, position: DeckLogPosition(stamp: stamp, consumed: consumed, url: url), records: records,
                        keptTotal: records.reduce(0) { $0 + $1.kept }, fold: fold, hasLines: withLines, partial: partial,
                        result: result)
        return (result, live)
    }

    /// Folds what was appended into `live`; false when the log must be read whole.
    private static func advance(_ live: inout Live, url: URL, stamp: DeckIncrementalLogs.FileStamp) -> Bool {
        guard let data = DeckLogAppend.read(url, after: live.position, stamp: stamp) else { return false }
        let start = live.position.consumed
        let (whole, rest, consumed) = DeckLogAppend.lines(data, start: start)
        let window = windowBytes
        for (offset, range) in whole {
            let slim = DeckLocalTrackAReader.withoutInlineImages(data.subdata(in: range), lineOffset: offset)
            let line = String(decoding: slim, as: UTF8.self)
            DeckClaudeQuestion.fold(line, at: offset, into: &live.fold)
            live.records.append(Record(offset: offset, kept: slim.count, line: live.hasLines ? line : nil))
            live.keptTotal += slim.count
        }
        // Lines the window no longer reaches: those before the last line whose later lines hold
        // the window's bytes.
        var drop = 0
        while live.records.count - drop > 1 && live.keptTotal - live.records[drop].kept >= window {
            live.keptTotal -= live.records[drop].kept
            drop += 1
        }
        if drop > 0 { live.records.removeFirst(drop) }
        let end = start + data.count
        // A read of the log's end stops at 64 MB: past that, read as before.
        if let first = live.records.first, end - first.offset > DeckLocalTrackAReader.maxReadBytes - DeckLocalTrackAReader.readChunkBytes {
            return false
        }
        var partial: (record: Record, bytes: Int)?
        if let rest {
            let slim = DeckLocalTrackAReader.withoutInlineImages(data.subdata(in: rest.range), lineOffset: rest.offset)
            partial = (Record(offset: rest.offset, kept: slim.count, line: String(decoding: slim, as: UTF8.self)), rest.range.count)
        }
        if consumed != live.position.consumed {
            let tail = consumed - start
            live.position.fingerprint = tail >= 64 ? data.subdata(in: (tail - 64)..<tail) : DeckLogAppend.fingerprint(url, before: consumed)
            live.position.consumed = consumed
        }
        live.stamp = stamp
        live.partial = partial
        live.result = output(live)
        return true
    }

    /// The window as a read of the log's end takes it now (the line still being written counted
    /// too), its question and its lines.
    private static func output(_ live: Live) -> Result {
        let window = windowBytes
        var total = live.keptTotal + (live.partial?.record.kept ?? 0)
        var first = 0
        let count = live.records.count + (live.partial == nil ? 0 : 1)
        while first < count - 1 && total - live.records[first].kept >= window {
            total -= live.records[first].kept
            first += 1
        }
        var fold = live.fold
        if let partial = live.partial?.record, let line = partial.line {
            DeckClaudeQuestion.fold(line, at: partial.offset, into: &fold)
        }
        let windowStart = first < live.records.count ? live.records[first].offset : (live.partial?.record.offset ?? Int.max)
        let question = fold.pending.flatMap { $0.offset >= windowStart ? $0.question : nil }
        var lines: [String]?
        if live.hasLines {
            lines = live.records[first...].map { $0.line ?? "" } + (live.partial?.record.line.map { [$0] } ?? [])
        }
        return Result(question: question, lines: lines)
    }
}

// MARK: - The context meter

/// The newest record a context meter reads from the end of a log (`scanTailProgressively`'s
/// match), followed as the log grows.
///
/// The meter used to scan the end of the log again (64 KB, then 256 KB, then 2 MB, newest line
/// first) whenever the log changed. Now each log keeps the newest matching whole line and where
/// it was read to; a read scans only the appended lines, newest first. A line still being written
/// is tried first and never kept. The kept match stands while its line is within the last 2 MB
/// (as the scan reaches); a line older than that, with nothing matching after it, gives nothing,
/// as the scan does. Read as before when the log is another file, shorter, rewritten, or grew by
/// more than the 2 MB the scan reaches.
final class DeckUsageScans: @unchecked Sendable {
    static let shared = DeckUsageScans()
    static let maxEntries = 32

    /// How far back the scan reaches (2 MB); a test sets less.
    @TaskLocal static var spanOverride: Int?
    static var span: Int { spanOverride ?? 2 << 20 }

    private struct Live {
        var position: DeckLogPosition
        /// The newest matching whole line, with where it starts.
        var committed: (value: DeckTokenUsageSnapshot, offset: Int)?
    }

    private final class Entry {
        let lock = NSLock()
        var live: Live?
        var used: UInt64 = 0
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    /// Whole scans and appended reads (tests and measurements).
    private(set) var wholeScans = 0
    private(set) var appendedReads = 0

    func forget() { lock.withLock { entries.removeAll() } }

    /// The newest line of the log's end `match` reads, as `scanTailProgressively` finds it.
    func usage(parser: String, url: URL, match: (Substring) -> DeckTokenUsageSnapshot?) -> DeckTokenUsageSnapshot? {
        let key = parser + "|" + url.path
        let entry: Entry = lock.withLock {
            clock &+= 1
            let found = entries[key] ?? Entry()
            found.used = clock
            entries[key] = found
            if entries.count > Self.maxEntries, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
                entries.removeValue(forKey: oldest)
            }
            return found
        }
        return entry.lock.withLock {
            guard let stamp = DeckIncrementalLogs.FileStamp(url) else {
                entry.live = nil
                return nil
            }
            if var live = entry.live, let data = DeckLogAppend.read(url, after: live.position, stamp: stamp, limit: Self.span) {
                let start = live.position.consumed
                let (whole, rest, consumed) = DeckLogAppend.lines(data, start: start)
                for (offset, range) in whole.reversed() {
                    let line = String(decoding: data.subdata(in: range), as: UTF8.self)
                    if let value = match(line[...]) {
                        live.committed = (value, offset)
                        break
                    }
                }
                let end = start + data.count
                let windowStart = end > Self.span ? end - Self.span : 0
                func inWindow(_ offset: Int) -> Bool { windowStart == 0 || offset > windowStart }
                var result: DeckTokenUsageSnapshot?
                if let rest, inWindow(rest.offset) {
                    result = match(String(decoding: data.subdata(in: rest.range), as: UTF8.self)[...])
                }
                if result == nil, let committed = live.committed, inWindow(committed.offset) {
                    result = committed.value
                }
                if consumed != start {
                    let tail = consumed - start
                    live.position.fingerprint = tail >= 64 ? data.subdata(in: (tail - 64)..<tail) : DeckLogAppend.fingerprint(url, before: consumed)
                    live.position.consumed = consumed
                }
                entry.live = live
                lock.withLock { appendedReads += 1 }
                return result
            }
            lock.withLock { wholeScans += 1 }
            let (result, live) = Self.scanWhole(url, stamp: stamp, match: match)
            entry.live = live
            return result
        }
    }

    /// `scanTailProgressively` (64 KB, 256 KB, then the whole span, newest line first), noting
    /// the newest matching whole line apart from the line still being written.
    private static func scanWhole(_ url: URL, stamp: DeckIncrementalLogs.FileStamp,
                                  match: (Substring) -> DeckTokenUsageSnapshot?) -> (DeckTokenUsageSnapshot?, Live?) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return (nil, nil) }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        guard size > 0 else {
            return (nil, Live(position: DeckLogPosition(stamp: stamp, consumed: 0, url: url), committed: nil))
        }
        let span = Self.span
        let windowStart = size > span ? size - span : 0
        // Where the last whole line ends, and the line still being written.
        var consumed = size
        var partialResult: DeckTokenUsageSnapshot?
        let tailRead = min(size, 64 * 1024)
        try? handle.seek(toOffset: UInt64(size - tailRead))
        var tail = (try? handle.read(upToCount: tailRead)) ?? Data()
        var tailStart = size - tailRead
        while tail.last != 0x0A {
            if let newline = tail.lastIndex(of: 0x0A) {
                consumed = tailStart + (newline - tail.startIndex) + 1
                break
            }
            // No newline in what was read: the line still being written goes further back.
            if tailStart == 0 { consumed = 0; break }
            let more = min(tailStart, 1024 * 1024)
            try? handle.seek(toOffset: UInt64(tailStart - more))
            tail = ((try? handle.read(upToCount: more)) ?? Data()) + tail
            tailStart -= more
        }
        if consumed < size, windowStart == 0 || consumed > windowStart {
            try? handle.seek(toOffset: UInt64(consumed))
            let rest = (try? handle.read(upToCount: size - consumed)) ?? Data()
            partialResult = match(String(decoding: rest, as: UTF8.self)[...])
        }
        // Whole lines, in widening windows, newest first.
        var committed: (value: DeckTokenUsageSnapshot, offset: Int)?
        var uncheckedEnd = consumed
        scan: for window in [64 << 10, 256 << 10, span] where uncheckedEnd > 0 {
            let start = max(windowStart, size > window ? size - window : 0)
            guard uncheckedEnd > start else { continue }
            try? handle.seek(toOffset: UInt64(start))
            guard let data = try? handle.read(upToCount: uncheckedEnd - start), !data.isEmpty else { break }
            var first = 0
            if start > 0 {
                // The bytes before the first newline end a line that starts further back.
                guard let newline = data.firstIndex(of: 0x0A) else { continue }
                first = newline - data.startIndex + 1
            }
            let (whole, _, _) = DeckLogAppend.lines(data.subdata(in: first..<data.count), start: start + first)
            let body = data.subdata(in: first..<data.count)
            for (offset, range) in whole.reversed() {
                if let value = match(String(decoding: body.subdata(in: range), as: UTF8.self)[...]) {
                    committed = (value, offset)
                    break scan
                }
            }
            uncheckedEnd = start + first
            if start == 0 || start == windowStart { break }
        }
        let live = Live(position: DeckLogPosition(stamp: stamp, consumed: consumed, url: url), committed: committed)
        return (partialResult ?? committed?.value, live)
    }
}
