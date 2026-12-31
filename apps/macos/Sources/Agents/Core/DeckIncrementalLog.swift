import Darwin
import Foundation

// MARK: - Folding a log record by record

/// The part of a log parser's state every parser has: the turns made so far.
protocol DeckLogFoldState {
    var turns: [DeckTranscriptTurn] { get set }
    /// The latest exchange of the agent's side chat among the records, and where its record starts.
    var sideChat: DeckLoggedSideChat? { get }
}

extension DeckLogFoldState {
    var sideChat: DeckLoggedSideChat? { nil }
}

struct DeckLoggedSideChat: Equatable {
    var question: String
    var answer: String
    var count: Int
    var offset: Int
}

/// An agent's JSON-lines log parser, written as a fold: each record changes the state the records
/// before it left. A parse of the whole window and a read of only what was appended since the last
/// read (`DeckIncrementalLogs`) run the same steps, so both give the same turns.
///
/// Some parsers need to know something of the whole window before folding a record (`Facts`):
/// Claude Code's abandoned rewind branches depend on the newest record; Codex leaves out a
/// function call that a later item reports. Facts are gathered from every record first; when
/// records appended later change what was gathered, `firstAffected` names the earliest record
/// already folded that would now fold differently, and the read folds again from there.
protocol DeckLogFold {
    associatedtype State: DeckLogFoldState
    associatedtype Facts

    /// The id prefix of the parser's turns (`finishedLog`).
    var prefix: String { get }
    func initialState() -> State
    func initialFacts() -> Facts
    /// The record's line as JSON; nil when it is not an object.
    func parse(_ record: DeckLocalTrackAReader.TailRecord) -> [String: Any]?
    /// What the record adds to the facts of the window.
    func gather(_ object: [String: Any], offset: Int, into facts: inout Facts)
    /// Derives what depends on every gathered record (after a batch of `gather`).
    func settle(_ facts: inout Facts)
    /// The earliest record folded so far (all start before `foldedBefore`) whose fold reads
    /// differently under `new` than under `old`; nil when there is none.
    func firstAffected(old: Facts, new: Facts, state: State, foldedBefore: Int) -> Int?
    /// One record (nil: its line is not a JSON object).
    func fold(_ object: [String: Any]?, offset: Int, facts: Facts, into state: inout State)
    /// After the last record.
    func finish(_ state: inout State)
}

extension DeckLogFold {
    func settle(_ facts: inout Facts) {}
    func finish(_ state: inout State) {}
}

/// For parsers that need no facts.
struct DeckNoLogFacts {}

extension DeckLocalTrackAReader {
    /// A window of a log parsed whole: facts from every record, then each record folded.
    static func foldWhole<F: DeckLogFold>(_ parser: F, window: LogWindow) -> DeckParsedLog? {
        guard !window.records.isEmpty else { return window.emptyResult }
        let objects = window.records.map(parser.parse)
        var facts = parser.initialFacts()
        for (record, object) in zip(window.records, objects) {
            if let object { parser.gather(object, offset: record.offset, into: &facts) }
        }
        parser.settle(&facts)
        var state = parser.initialState()
        for (record, object) in zip(window.records, objects) {
            parser.fold(object, offset: record.offset, facts: facts, into: &state)
            stampLogOffsets(&state.turns, offset: record.offset)
        }
        parser.finish(&state)
        return finishedLog(state.turns, sideChat: state.sideChat, prefix: parser.prefix, window: window)
    }
}

// MARK: - Reading only what was appended

/// The end of each agent log Deck shows, read once and then only as far as it grew.
///
/// Deck read and parsed the last 4 MB of a log again whenever it changed (50-90 ms for a Claude
/// Code log, on every refresh of a working tab). Now each log keeps where it was read to, the
/// parser's state and facts there, and a few earlier states (checkpoints) to fold again from when
/// an appended record changes how a recent one reads. A read takes the appended bytes, folds
/// their whole lines and returns the result; a last line still being written is folded into a
/// copy only. The log is read whole again when it was replaced (another file, a different inode),
/// truncated or rewritten (the bytes before where it was read to changed), when the window's start
/// moves (`windowQuantum`), and when a fact changes for a record older than the checkpoints.
final class DeckIncrementalLogs: @unchecked Sendable {
    static let shared = DeckIncrementalLogs()

    /// Logs kept whatever they take: the shown tab's and the last few before it.
    static let alwaysKept = 12
    /// More than those are kept while all of them take no more than this (`Entry.memory`). A log
    /// takes 1 to 1.5 MB as a rule and up to 4 MB, so a day's 30 to 40 agent tabs fit: coming
    /// back to one reads what was appended to its log, not the last 4 MB of it again.
    static let keptBytes = 64 * 1024 * 1024
    /// A checkpoint is kept every this many bytes of lines folded, at most `maxCheckpoints`.
    static let checkpointSpacing = 32 * 1024
    static let maxCheckpoints = 6
    /// More appended than this at once is read as a whole window.
    static let maxAppendedRead = 8 * 1024 * 1024

    private let limit: Int
    private let lock = NSLock()
    private var entries: [String: (entry: AnyObject, used: UInt64, bytes: Int)] = [:]
    private var clock: UInt64 = 0

    init(keptBytes: Int = DeckIncrementalLogs.keptBytes) {
        limit = keptBytes
    }

    /// How each read went (tests and measurements).
    struct Stats: Equatable {
        var unchanged = 0
        var appended = 0
        var refolded = 0
        var whole = 0
    }
    private var statsStorage = Stats()
    var stats: Stats { lock.withLock { statsStorage } }
    /// The logs kept, and about what they take (tests and measurements).
    var kept: (logs: Int, bytes: Int) { lock.withLock { (entries.count, entries.values.reduce(0) { $0 + $1.bytes }) } }

    func forget() {
        lock.withLock { entries.removeAll() }
    }

    /// Lets go of the logs read longest ago while there are more than `alwaysKept` and all of
    /// them take more than the limit. Called with the lock held.
    private func letGo() {
        var total = entries.values.reduce(0) { $0 + $1.bytes }
        guard total > limit, entries.count > Self.alwaysKept else { return }
        for (key, old) in entries.sorted(by: { $0.value.used < $1.value.used }) {
            guard total > limit, entries.count > Self.alwaysKept else { return }
            entries.removeValue(forKey: key)
            total -= old.bytes
        }
    }

    /// The end of the log at `url` parsed by `parser`, as `foldWhole` over the log's end window
    /// (`readEndWindow`) gives it.
    func log<F: DeckLogFold>(_ parser: F, key: String, url: URL) -> DeckParsedLog? {
        let entry: Entry<F> = lock.withLock {
            clock &+= 1
            if let found = entries[key], let entry = found.entry as? Entry<F> {
                entries[key] = (entry, clock, found.bytes)
                return entry
            }
            let entry = Entry<F>()
            entries[key] = (entry, clock, 0)
            return entry
        }
        let (result, how, bytes) = entry.lock.withLock {
            let (result, how) = entry.read(parser, url: url)
            return (result, how, how == .unchanged ? nil : entry.memory)
        }
        lock.withLock {
            if let bytes, let found = entries[key], found.entry === entry {
                entries[key] = (entry, found.used, bytes)
                letGo()
            }
            switch how {
            case .unchanged: statsStorage.unchanged += 1
            case .appended: statsStorage.appended += 1
            case .refolded: statsStorage.refolded += 1
            case .whole: statsStorage.whole += 1
            }
        }
        return result
    }

    enum ReadKind { case unchanged, appended, refolded, whole }

    struct FileStamp: Equatable {
        var dev: Int32
        var ino: UInt64
        var size: Int
        var mtimeSec: Int
        var mtimeNsec: Int

        init?(_ url: URL) {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            dev = st.st_dev
            ino = st.st_ino
            size = Int(st.st_size)
            mtimeSec = st.st_mtimespec.tv_sec
            mtimeNsec = st.st_mtimespec.tv_nsec
        }
    }

    final class Entry<F: DeckLogFold> {
        let lock = NSLock()
        private var stamp: FileStamp?
        private var result: DeckParsedLog?
        private var live: Live?

        typealias Record = DeckLocalTrackAReader.TailRecord

        struct Checkpoint {
            var offset: Int
            var state: F.State
            var tailIndex: Int
        }

        /// What a read needs to go on from where the last one stopped.
        struct Live {
            var dev: Int32
            var ino: UInt64
            /// Where the window starts (its first record), and whether the log has more before it.
            var anchor: Int
            var truncated: Bool
            /// Just past the last whole line folded.
            var consumed: Int
            /// The bytes just before `consumed`, to tell the log was rewritten.
            var fingerprint: Data
            /// Each whole line of the window: where it starts and its length without images.
            var lineOffsets: [Int]
            var lineKept: [Int]
            var facts: F.Facts
            var state: F.State
            var checkpoints: [Checkpoint] = []
            /// The records from the oldest checkpoint on.
            var tail: [Record] = []
            var sinceCheckpoint = Int.max
        }

        /// About what the entry takes: the turns, the lines kept to fold again, and what each
        /// checkpoint has of its own (its list of turns and the last one's steps; the texts are
        /// shared).
        var memory: Int {
            guard let live else { return DeckTranscriptTurn.memory(of: result?.turns ?? []) }
            var bytes = DeckTranscriptTurn.memory(of: live.state.turns)
            bytes += live.tail.reduce(0) { $0 + MemoryLayout<Record>.stride + $1.line.utf8.count }
            bytes += live.lineOffsets.count * 2 * MemoryLayout<Int>.stride
            for checkpoint in live.checkpoints {
                let turns = checkpoint.state.turns
                bytes += turns.count * MemoryLayout<DeckTranscriptTurn>.stride
                    + (turns.last?.steps.count ?? 0) * (MemoryLayout<DeckTimelineStep>.stride + MemoryLayout<DeckToolSummary>.stride)
            }
            return bytes
        }

        func read(_ parser: F, url: URL) -> (DeckParsedLog?, ReadKind) {
            // Taken before reading: content appended during the read changes it again, so the
            // next call reads once more instead of keeping a stale result.
            guard let now = FileStamp(url) else {
                stamp = nil
                live = nil
                result = nil
                return (nil, .whole)
            }
            if now == stamp { return (result, .unchanged) }
            if var current = live, current.dev == now.dev, current.ino == now.ino, now.size >= current.consumed,
               now.size - current.consumed <= DeckIncrementalLogs.maxAppendedRead {
                // The kept state is changed in place: a read that gives up leaves it unusable.
                live = nil
                if let advanced = advance(&current, parser: parser, url: url) {
                    live = current
                    stamp = now
                    result = advanced.log
                    return (advanced.log, advanced.refolded ? .refolded : .appended)
                }
            }
            let (log, fresh) = Self.whole(parser, url: url, stamp: now)
            live = fresh
            stamp = now
            result = log
            return (log, .whole)
        }

        /// The window read whole: its result, and what the next read goes on from (nil when the
        /// window could not be kept: the read hit `maxReadBytes`).
        static func whole(_ parser: F, url: URL, stamp: FileStamp) -> (DeckParsedLog?, Live?) {
            let read = DeckLocalTrackAReader.readEndWindow(at: url)
            let window = DeckLocalTrackAReader.LogWindow(records: read.records, truncated: read.truncated, before: nil)
            guard !read.capped else { return (DeckLocalTrackAReader.foldWhole(parser, window: window), nil) }
            let partial = read.lastIsPartial ? read.records.last : nil
            let whole = read.lastIsPartial ? Array(read.records.dropLast()) : read.records
            let wholeKept = read.lastIsPartial ? Array(read.kept.dropLast()) : read.kept
            let consumed = partial?.offset ?? read.end
            var live = Live(dev: stamp.dev, ino: stamp.ino, anchor: read.records.first?.offset ?? 0, truncated: read.truncated,
                            consumed: consumed, fingerprint: Self.fingerprint(url, before: consumed),
                            lineOffsets: whole.map(\.offset), lineKept: wholeKept,
                            facts: parser.initialFacts(), state: parser.initialState())
            let objects = whole.map(parser.parse)
            for (record, object) in zip(whole, objects) {
                if let object { parser.gather(object, offset: record.offset, into: &live.facts) }
            }
            parser.settle(&live.facts)
            Self.foldRecords(whole, objects: objects, parser: parser, into: &live)
            guard let log = Self.output(live, partial: partial, parser: parser) else {
                return (DeckLocalTrackAReader.foldWhole(parser, window: window), live)
            }
            return (log, live)
        }

        /// The appended bytes folded into `live`; nil when the window must be read whole.
        /// `refolded`: records already folded were folded again from a checkpoint.
        private func advance(_ live: inout Live, parser: F, url: URL) -> (log: DeckParsedLog?, refolded: Bool)? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            // Rewritten in place: the bytes before where it was read to are not the same.
            if !live.fingerprint.isEmpty {
                let start = live.consumed - live.fingerprint.count
                guard (try? handle.seek(toOffset: UInt64(start))) != nil,
                      (try? handle.read(upToCount: live.fingerprint.count)) == live.fingerprint else { return nil }
            }
            guard (try? handle.seek(toOffset: UInt64(live.consumed))) != nil else { return nil }
            let appended = (try? handle.readToEnd()) ?? Data()
            let end = live.consumed + appended.count

            // Split into whole lines and the last one still being written.
            var records: [Record] = []
            var kept: [Int] = []
            var lineStart = 0
            for newline in DeckLocalTrackAReader.positions(of: 0x0A, in: appended) {
                if newline > lineStart {
                    let offset = live.consumed + lineStart
                    let slim = DeckLocalTrackAReader.withoutInlineImages(appended.subdata(in: lineStart..<newline), lineOffset: offset)
                    records.append(Record(offset: offset, line: String(decoding: slim, as: UTF8.self)))
                    kept.append(slim.count)
                }
                lineStart = newline + 1
            }
            var partial: Record?
            var partialKept = 0
            if lineStart < appended.count {
                let offset = live.consumed + lineStart
                let slim = DeckLocalTrackAReader.withoutInlineImages(appended.subdata(in: lineStart..<appended.count), lineOffset: offset)
                partial = Record(offset: offset, line: String(decoding: slim, as: UTF8.self))
                partialKept = slim.count
            }

            // Where a whole read would start the window now (the last line counts too).
            guard end - live.anchor <= DeckLocalTrackAReader.maxReadBytes - DeckLocalTrackAReader.readChunkBytes else { return nil }
            let allOffsets = live.lineOffsets + records.map(\.offset)
            let allKept = live.lineKept + kept
            let start = DeckLocalTrackAReader.windowStart(offsets: allOffsets + (partial.map { [$0.offset] } ?? []),
                                                          kept: allKept + (partial == nil ? [] : [partialKept]))
            if let start {
                guard start == live.anchor else { return nil }
            } else if live.truncated {
                return nil
            }

            var facts = live.facts
            let objects = records.map(parser.parse)
            for (record, object) in zip(records, objects) {
                if let object { parser.gather(object, offset: record.offset, into: &facts) }
            }
            parser.settle(&facts)
            var refolded = false
            if let affected = parser.firstAffected(old: live.facts, new: facts, state: live.state,
                                                   foldedBefore: records.first?.offset ?? end) {
                guard let index = live.checkpoints.lastIndex(where: { $0.offset <= affected }) else { return nil }
                let checkpoint = live.checkpoints[index]
                let replay = Array(live.tail[checkpoint.tailIndex...])
                live.state = checkpoint.state
                live.tail.removeSubrange(checkpoint.tailIndex...)
                live.checkpoints.removeSubrange(index...)
                live.sinceCheckpoint = Int.max
                live.facts = facts
                Self.foldRecords(replay, objects: replay.map(parser.parse), parser: parser, into: &live)
                refolded = true
            }
            live.facts = facts
            Self.foldRecords(records, objects: objects, parser: parser, into: &live)
            live.lineOffsets = allOffsets
            live.lineKept = allKept
            let consumed = partial?.offset ?? end
            if consumed != live.consumed {
                live.fingerprint = appended.subdata(in: max(0, consumed - live.consumed - 64)..<(consumed - live.consumed))
                if live.fingerprint.count < 64 {
                    live.fingerprint = Self.fingerprint(url, before: consumed)
                }
            }
            live.consumed = consumed
            if let log = Self.output(live, partial: partial, parser: parser) {
                return (log, refolded)
            }
            // The last line, still being written, changes how a folded record reads: this
            // result comes from the window parsed whole; the kept state goes on as it is.
            let read = DeckLocalTrackAReader.readEndWindow(at: url)
            return (DeckLocalTrackAReader.foldWhole(parser, window: DeckLocalTrackAReader.LogWindow(
                records: read.records, truncated: read.truncated, before: nil)), refolded)
        }

        private static func foldRecords(_ records: [Record], objects: [[String: Any]?], parser: F, into live: inout Live) {
            for (record, object) in zip(records, objects) {
                if live.sinceCheckpoint >= DeckIncrementalLogs.checkpointSpacing {
                    live.checkpoints.append(Checkpoint(offset: record.offset, state: live.state, tailIndex: live.tail.count))
                    live.sinceCheckpoint = 0
                    if live.checkpoints.count > DeckIncrementalLogs.maxCheckpoints {
                        live.checkpoints.removeFirst()
                        let cut = live.checkpoints[0].tailIndex
                        live.tail.removeFirst(cut)
                        for i in live.checkpoints.indices { live.checkpoints[i].tailIndex -= cut }
                    }
                }
                live.tail.append(record)
                live.sinceCheckpoint += record.line.utf8.count
                parser.fold(object, offset: record.offset, facts: live.facts, into: &live.state)
                DeckLocalTrackAReader.stampLogOffsets(&live.state.turns, offset: record.offset)
            }
        }

        /// The result for `live` with the last line (still being written) folded into a copy;
        /// nil when that line changes a fact a folded record reads.
        private static func output(_ live: Live, partial: Record?, parser: F) -> DeckParsedLog?? {
            var state = live.state
            if let partial, let object = parser.parse(partial) {
                var facts = live.facts
                parser.gather(object, offset: partial.offset, into: &facts)
                parser.settle(&facts)
                if parser.firstAffected(old: live.facts, new: facts, state: state, foldedBefore: partial.offset) != nil {
                    return nil
                }
                parser.fold(object, offset: partial.offset, facts: facts, into: &state)
                DeckLocalTrackAReader.stampLogOffsets(&state.turns, offset: partial.offset)
            }
            parser.finish(&state)
            let window = DeckLocalTrackAReader.LogWindow(records: [], truncated: live.truncated, before: nil)
            return .some(DeckLocalTrackAReader.finishedLog(state.turns, sideChat: state.sideChat, prefix: parser.prefix, window: window))
        }

        private static func fingerprint(_ url: URL, before offset: Int) -> Data {
            guard offset > 0, let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
            defer { try? handle.close() }
            let start = max(0, offset - 64)
            guard (try? handle.seek(toOffset: UInt64(start))) != nil else { return Data() }
            return (try? handle.read(upToCount: offset - start)) ?? Data()
        }
    }
}

extension DeckTranscriptTurn {
    /// About what turns take in memory: the turns and steps, and their texts. A quick count, to
    /// bound what is kept, not an exact one.
    static func memory(of turns: [DeckTranscriptTurn]) -> Int {
        // A string kept on the heap has a header; the short ones have none.
        func text(_ string: String?) -> Int {
            guard let string else { return 0 }
            // Of a string from JSON, only its length in UTF-16 is known without going through it.
            let bytes = string.isContiguousUTF8 ? string.utf8.count : string.utf16.count * 2
            return bytes > 15 ? bytes + 32 : 0
        }
        var bytes = 0
        for turn in turns {
            bytes += MemoryLayout<DeckTranscriptTurn>.stride + text(turn.text) + text(turn.thinking) + text(turn.output)
            bytes += turn.tools.count * MemoryLayout<DeckToolSummary>.stride
            for step in turn.steps {
                bytes += MemoryLayout<DeckTimelineStep>.stride + text(step.id) + text(step.itemID) + text(step.text)
                guard let tool = step.tool else { continue }
                bytes += text(tool.detail) + text(tool.output) + text(tool.hint) + text(tool.resultSummary)
                for change in tool.fileChanges ?? [] {
                    bytes += MemoryLayout<DeckToolFileChange>.stride + text(change.path)
                    for hunk in change.hunks { bytes += hunk.lines.reduce(0) { $0 + MemoryLayout<String>.stride + text($1) } }
                }
                for todo in tool.todos ?? [] { bytes += MemoryLayout<DeckToolTodo>.stride + text(todo.text) }
            }
        }
        return bytes
    }
}
