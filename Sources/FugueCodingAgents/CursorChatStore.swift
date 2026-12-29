import Foundation
import FugueFoundation
import os
import SQLite3

// MARK: - Cursor CLI (`cursor-agent` / `agent`): `~/.cursor/chats/<md5 of workspace>/<chat id>/store.db`

/// Reads the Cursor CLI's own chat store, the structured source for Track A.
///
/// `meta` row `0` holds hex-encoded JSON whose `latestRootBlobId` names a protobuf blob listing the
/// conversation's message blob IDs (field 1, 32-byte SHA-256, in order). Each message blob is JSON in
/// the AI SDK shape: `role` plus `content` parts typed `text`, `reasoning`, `tool-call` and
/// `tool-result`. The CLI advances the root after every step, so the store streams a turn step by
/// step. Its `agent-transcripts/*.jsonl` is not used: it folds thinking into the reply text.
///
/// Blobs are content-addressed, so a message is parsed once and cached by ID; only the root is
/// re-read when the database changes. Messages are reduced to what the renderer needs (prompt text,
/// reply text, tool names and arguments) so tool results and thinking never stay in memory.
public final class CursorChatStoreReader: @unchecked Sendable {
    public static let shared = CursorChatStoreReader()

    public struct Snapshot {
        /// The chat name Cursor generates after the first turn (`New Agent` until then).
        public let title: String?
        public let steps: [[String: Any]]

        public init(title: String?, steps: [[String: Any]]) {
            self.title = title
            self.steps = steps
        }
    }

    private struct CachedSummary {
        var isQuiet: Bool
        var value: AgentTrackATranscript?
    }

    private struct RenderKey: Hashable {
        var maxTurns: Int
        var includeThinking: Bool
    }

    private struct Entry {
        var stamp: SQLiteQueryOnlyReader.FileStamp
        var rootID: String
        var snapshot: Snapshot
        var messages: [String: [String: Any]]
        var retainedTurnLimit: Int
        var renderedLinesByKey: [RenderKey: [String]] = [:]
        var cachedSummary: CachedSummary?
    }

    private struct CacheState {
        var entries: LRUCache<String, Entry>
        var evictionEpoch: UInt64 = 0

        init(capacity: Int) {
            self.entries = LRUCache<String, Entry>(capacity: capacity)
        }
    }

    private let cacheState: OSAllocatedUnfairLock<CacheState>
    private let maxCachedEntries: Int
    private let maxRetainedTurns: Int
    private let maxRetainedMessages: Int
    public static let defaultMaxRetainedTurns = 8
    public static let defaultMaxRetainedMessages = 512
    private static let maxMessageBytes = 2 * 1024 * 1024
    private static let summaryQuietThresholdSeconds: TimeInterval = 10.0
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public init(
        maxCachedEntries: Int = 64,
        maxRetainedTurns: Int = CursorChatStoreReader.defaultMaxRetainedTurns,
        maxRetainedMessages: Int = CursorChatStoreReader.defaultMaxRetainedMessages
    ) {
        let clampedEntries = max(1, maxCachedEntries)
        self.maxCachedEntries = clampedEntries
        self.maxRetainedTurns = max(1, maxRetainedTurns)
        self.maxRetainedMessages = max(4, maxRetainedMessages)
        self.cacheState = OSAllocatedUnfairLock(uncheckedState: CacheState(capacity: clampedEntries))
    }

    public var cachedEntryCount: Int {
        cacheState.withLockUnchecked { $0.entries.count }
    }

    public func cachedMessageCount(for path: String) -> Int? {
        cacheState.withLockUnchecked { $0.entries[path]?.messages.count }
    }

    public func evict(path: String) {
        cacheState.withLockUnchecked { state in
            state.evictionEpoch &+= 1
            state.entries.removeValue(forKey: path)
        }
    }

    public func clear() {
        cacheState.withLockUnchecked { state in
            state.evictionEpoch &+= 1
            state.entries.removeAll()
        }
    }

    public func snapshot(at url: URL) -> Snapshot? {
        loadEntry(at: url, requiredTurns: maxRetainedTurns)?.entry.snapshot
    }

    /// Returns rendered virtual screen lines and optional turn summary for a Cursor chat store,
    /// caching rendered output per `(rootID, maxTurns)` and summary per `(rootID, isQuiet)` so
    /// unchanged DB stamps return in O(1) without re-rendering full history or holding locks
    /// across SQLite/JSON work.
    public func reading(
        at url: URL,
        maxTurns: Int,
        includeSummary: Bool,
        includeThinking: Bool = false,
        adapter: CodingAgentAdapter
    ) -> AgentTranscriptReading? {
        let path = url.path
        let requiredTurns = max(maxRetainedTurns, max(1, maxTurns))
        guard let loaded = loadEntry(at: url, requiredTurns: requiredTurns) else { return nil }
        let modifiedAt = loaded.stamp.modifiedAt
        let fileAgeSeconds = max(0, Date().timeIntervalSince(modifiedAt))
        let isQuiet = fileAgeSeconds >= Self.summaryQuietThresholdSeconds

        let renderKey = RenderKey(maxTurns: maxTurns, includeThinking: includeThinking)
        let lines: [String]
        if let cachedLines = loaded.entry.renderedLinesByKey[renderKey] {
            lines = cachedLines
        } else {
            lines = adapter.renderVirtualScreen(
                steps: loaded.entry.snapshot.steps,
                maxTurns: maxTurns,
                includeThinking: includeThinking
            )
            cacheState.withLockUnchecked { state in
                if state.evictionEpoch == loaded.epoch,
                   var current = state.entries[path],
                   current.rootID == loaded.entry.rootID {
                    current.renderedLinesByKey[renderKey] = lines
                    state.entries.set(current, for: path)
                }
            }
        }

        let summary: AgentTrackATranscript?
        if includeSummary {
            if let cached = loaded.entry.cachedSummary, cached.isQuiet == isQuiet {
                summary = cached.value
            } else {
                let computed = adapter.summarizeLatestTurn(loaded.entry.snapshot.steps, fileAgeSeconds: fileAgeSeconds)
                cacheState.withLockUnchecked { state in
                    if state.evictionEpoch == loaded.epoch,
                       var current = state.entries[path],
                       current.rootID == loaded.entry.rootID {
                        current.cachedSummary = CachedSummary(isQuiet: isQuiet, value: computed)
                        state.entries.set(current, for: path)
                    }
                }
                summary = computed
            }
        } else {
            summary = nil
        }

        return AgentTranscriptReading(
            lines: lines,
            summary: summary,
            modifiedAt: modifiedAt,
            fileStamp: AgentTranscriptFileStamp(sqliteStamp: loaded.stamp)
        )
    }

    private func loadEntry(
        at url: URL,
        requiredTurns: Int
    ) -> (entry: Entry, stamp: SQLiteQueryOnlyReader.FileStamp, epoch: UInt64)? {
        let path = url.path
        guard let stamp = SQLiteQueryOnlyReader.statPair(dbPath: path, walPath: path + "-wal") else { return nil }

        let (startEpoch, cached, fastHit): (UInt64, Entry?, Entry?) = cacheState.withLockUnchecked { state in
            let epoch = state.evictionEpoch
            let entry = state.entries[path]
            if let entry, entry.stamp == stamp, entry.retainedTurnLimit >= requiredTurns {
                _ = state.entries.value(for: path)
                return (epoch, entry, entry)
            }
            return (epoch, entry, nil)
        }
        if let fastHit {
            return (fastHit, stamp, startEpoch)
        }

        // Perform SQLite & JSON decoding completely outside the lock.
        return SQLiteQueryOnlyReader.withConnection(dbPath: path) { db in
            guard let meta = Self.meta(db),
                  let rootID = (meta["latestRootBlobId"] as? String)?.lowercased(), !rootID.isEmpty else {
                // Return the cached entry's own stamp on failure so callers never mistake a failed
                // read for having synced the newer on-disk `stamp`.
                return cached.map { ($0, $0.stamp, startEpoch) }
            }
            let title = (meta["name"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

            if let cached, cached.rootID == rootID, cached.retainedTurnLimit >= requiredTurns {
                return cacheState.withLockUnchecked { state in
                    if state.evictionEpoch == startEpoch {
                        if var live = state.entries[path], live.rootID == rootID, live.retainedTurnLimit >= requiredTurns {
                            if stamp != live.stamp {
                                // Always adopt the freshly verified stamp for the same rootID,
                                // including WAL checkpoint/deletion where `stamp.modifiedAt` may
                                // be older than the removed WAL's timestamp.
                                live.stamp = stamp
                                live.snapshot = Snapshot(title: title, steps: live.snapshot.steps)
                                state.entries.set(live, for: path)
                            }
                            return (live, live.stamp, startEpoch)
                        } else if let live = state.entries[path], live.retainedTurnLimit >= requiredTurns {
                            return (live, live.stamp, startEpoch)
                        } else {
                            var updated = cached
                            updated.stamp = stamp
                            updated.snapshot = Snapshot(title: title, steps: cached.snapshot.steps)
                            state.entries.set(updated, for: path)
                            return (updated, stamp, startEpoch)
                        }
                    }
                    var detached = cached
                    detached.stamp = stamp
                    detached.snapshot = Snapshot(title: title, steps: cached.snapshot.steps)
                    return (detached, stamp, startEpoch)
                }
            }

            guard let root = Self.blob(db, id: rootID) else {
                return cached.map { ($0, $0.stamp, startEpoch) }
            }

            // Walk newest -> oldest so only the last `requiredTurns` user turns (and at most
            // `maxRetainedMessages` non-empty messages) are loaded from SQLite and retained in RAM.
            let previous = cached?.messages ?? [:]
            let allIDs = Self.messageIDs(inRoot: root)
            var messages: [String: [String: Any]] = [:]
            var reversedSteps: [[String: Any]] = []
            var userTurnsSeen = 0
            for id in allIDs.reversed() {
                let message: [String: Any]? = autoreleasepool {
                    if let known = previous[id] {
                        return known
                    } else if let data = Self.blob(db, id: id), data.count <= Self.maxMessageBytes,
                              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                        return Self.reduced(object)
                    } else {
                        return nil
                    }
                }
                guard let message else { continue }
                messages[id] = message
                if !message.isEmpty {
                    reversedSteps.append(message)
                    if CursorTranscriptRenderer.promptText(message) != nil {
                        userTurnsSeen += 1
                        if userTurnsSeen >= requiredTurns {
                            break
                        }
                    }
                    if reversedSteps.count >= maxRetainedMessages {
                        break
                    }
                }
            }
            let steps = Array(reversedSteps.reversed())
            let snapshot = Snapshot(title: title, steps: steps)
            let entry = Entry(
                stamp: stamp,
                rootID: rootID,
                snapshot: snapshot,
                messages: messages,
                retainedTurnLimit: requiredTurns
            )
            return cacheState.withLockUnchecked { state in
                if state.evictionEpoch == startEpoch {
                    if var live = state.entries[path], live.rootID == rootID, live.retainedTurnLimit >= requiredTurns {
                        if stamp != live.stamp {
                            live.stamp = stamp
                            live.snapshot = Snapshot(title: title, steps: live.snapshot.steps)
                            state.entries.set(live, for: path)
                        }
                        return (live, live.stamp, startEpoch)
                    }
                    let isOlderStamp = state.entries[path].map { stamp.modifiedAt < $0.stamp.modifiedAt } ?? false
                    if !isOlderStamp {
                        state.entries.set(entry, for: path)
                    }
                }
                return (entry, stamp, startEpoch)
            }
        } ?? cached.map { ($0, $0.stamp, startEpoch) }
    }

    // MARK: Decoding

    /// `meta` stores its JSON hex-encoded; accept plain JSON too.
    public static func decodeMeta(_ value: String) -> [String: Any]? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let data: Data
        if trimmed.hasPrefix("{") {
            data = Data(trimmed.utf8)
        } else {
            guard let decoded = hexData(trimmed) else { return nil }
            data = decoded
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Encodes `data` as lowercase hexadecimal using a static ASCII lookup table without `String(format:)`.
    public static func hexString(for data: Data) -> String {
        guard !data.isEmpty else { return "" }
        return String(unsafeUninitializedCapacity: data.count * 2) { buffer in
            var outIndex = 0
            for byte in data {
                buffer[outIndex] = hexDigits[Int(byte >> 4)]
                buffer[outIndex + 1] = hexDigits[Int(byte & 0x0F)]
                outIndex += 2
            }
            return outIndex
        }
    }

    /// Field 1 entries of the root blob that are 32-byte blob IDs, in order.
    public static func messageIDs(inRoot data: Data) -> [String] {
        let fields = ProtobufWireScanner.scanLenient(data)
        return (fields.bytes[1] ?? []).compactMap { blob in
            guard blob.count == 32 else { return nil }
            return hexString(for: blob)
        }
    }

    /// Keeps the parts the renderer reads. Returns an empty dictionary for messages it never shows
    /// (system, tool results), so they are cached but not rendered.
    public static func reduced(_ message: [String: Any]) -> [String: Any] {
        let role = (message["role"] as? String) ?? ""
        guard role == "user" || role == "assistant" else { return [:] }
        // Context Cursor injects as a user message (`<user_info>`, rules) is a plain string; typed
        // prompts are part arrays. A retry notice can be either.
        if role == "user", let text = message["content"] as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines) == CursorTranscriptRenderer.interruptionNotice
                ? ["role": "user", "interruption": true] : [:]
        }
        guard let parts = message["content"] as? [[String: Any]] else { return [:] }
        let kept: [[String: Any]] = parts.compactMap { part in
            switch (part["type"] as? String) ?? "" {
            case "text":
                return ["type": "text", "text": (part["text"] as? String) ?? ""]
            case "reasoning":
                let raw = (part["text"] as? String) ?? (part["reasoning"] as? String) ?? ""
                guard let summary = AntigravityTranscriptRenderer.thinkingSummary(from: raw) else { return nil }
                return ["type": "reasoning", "text": summary]
            case "tool-call":
                var call: [String: Any] = ["type": "tool-call", "toolName": (part["toolName"] as? String) ?? "Tool"]
                if let args = part["args"] as? [String: Any] {
                    call["args"] = args.filter { $0.value is String || $0.value is NSNumber }
                }
                return call
            default:
                return nil
            }
        }
        return kept.isEmpty ? [:] : ["role": role, "content": kept]
    }

    // MARK: SQLite

    private static func meta(_ db: OpaquePointer) -> [String: Any]? {
        SQLiteQueryOnlyReader.withStatement(db, sql: "SELECT value FROM meta WHERE key = '0'") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let text = SQLiteQueryOnlyReader.columnString(statement, index: 0)
            return text.isEmpty ? nil : decodeMeta(text)
        }
    }

    private static func blob(_ db: OpaquePointer, id: String) -> Data? {
        SQLiteQueryOnlyReader.withStatement(db, sql: "SELECT data FROM blobs WHERE id = ?") { statement in
            SQLiteQueryOnlyReader.bindText(statement, index: 1, value: id)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return SQLiteQueryOnlyReader.columnBlob(statement, index: 0)
        }
    }

    private static func hexData(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var data = Data(capacity: text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

/// Renders reduced Cursor chat messages (see `CursorChatStoreReader.reduced`) into the shared
/// agent-style virtual screen.
public enum CursorTranscriptRenderer: Sendable {
    /// What Cursor submits when it retries a step after a dropped connection; not a user turn.
    public static let interruptionNotice = "Your previous response was interrupted. Continue from where you left off."

    public static func promptText(_ step: [String: Any]) -> String? {
        guard (step["role"] as? String) == "user", let parts = step["content"] as? [[String: Any]] else { return nil }
        let raw = parts.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        let text: String
        if let start = raw.range(of: "<user_query>"),
           let end = raw.range(of: "</user_query>", range: start.upperBound..<raw.endIndex) {
            text = String(raw[start.upperBound..<end.lowerBound])
        } else {
            text = raw
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<"), trimmed != interruptionNotice else { return nil }
        return trimmed
    }

    public static func isInterruption(_ step: [String: Any]) -> Bool {
        guard (step["role"] as? String) == "user" else { return false }
        if step["interruption"] as? Bool == true { return true }
        let parts = (step["content"] as? [[String: Any]]) ?? []
        let text = parts.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return text == interruptionNotice
    }

    public static func render(_ steps: [[String: Any]], includeThinking: Bool = false) -> [String] {
        var builder = AgentVirtualScreenBuilder()
        var lastReply = ""
        var retrying = false
        for step in steps {
            if isInterruption(step) {
                retrying = true
                continue
            }
            if let prompt = promptText(step) {
                builder.appendPrompt(prompt)
                retrying = false
                continue
            }
            guard (step["role"] as? String) == "assistant", let parts = step["content"] as? [[String: Any]] else { continue }
            for part in parts {
                switch (part["type"] as? String) ?? "" {
                case "reasoning":
                    guard includeThinking else { continue }
                    let raw = (part["text"] as? String) ?? (part["reasoning"] as? String) ?? ""
                    if let summary = AntigravityTranscriptRenderer.thinkingSummary(from: raw) {
                        builder.appendThinkingSummary(summary)
                    }
                case "text":
                    let reply = ((part["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !reply.isEmpty else { continue }
                    // After a dropped connection Cursor asks the model to continue, and it often
                    // repeats its last reply verbatim.
                    if retrying && reply == lastReply { continue }
                    retrying = false
                    lastReply = reply
                    builder.appendReply(reply)
                case "tool-call":
                    retrying = false
                    let name = (part["toolName"] as? String) ?? "Tool"
                    let args = part["args"] as? [String: Any]
                    let detail: String
                    if name == "AskQuestion" || name == "ask_question" {
                        let title = (args?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let firstPrompt = ((args?["questions"] as? [[String: Any]])?.first?["prompt"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        if !title.isEmpty && !firstPrompt.isEmpty {
                            detail = AgentTranscriptExtractor.truncateInline("\(title): \(firstPrompt)", maxLength: 140)
                        } else {
                            detail = AgentTranscriptExtractor.truncateInline(title.isEmpty ? firstPrompt : title, maxLength: 140)
                        }
                    } else {
                        detail = AgentVirtualScreenBuilder.detail(name: name, input: args)
                    }
                    builder.appendTool(name: displayName(forTool: name, args: args), detail: detail)
                default:
                    continue
                }
            }
        }
        return builder.lines
    }

    public static func displayName(forTool name: String, args: [String: Any]?) -> String {
        switch name {
        case "StrReplace", "MultiStrReplace", "EditNotebook": return "Edit"
        case "CallDynamicTool": return (args?["toolName"] as? String).map(AgentVirtualScreenBuilder.upperCamel) ?? name
        default: return name
        }
    }
}
