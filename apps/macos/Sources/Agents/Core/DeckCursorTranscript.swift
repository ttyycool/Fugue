import CryptoKit
import Foundation
import SQLite3

/// Cursor's CLI agent (`cursor-agent`, also installed as `agent`) keeps each chat in SQLite:
/// `~/.cursor/chats/<md5 of the folder>/<chat id>/store.db`, with
///
/// - `meta`: one row, hex of JSON naming `latestRootBlobId`;
/// - `blobs`: content-addressed records. The root is protobuf whose field 1 lists, in order, the
///   ids of the messages in the agent's context; each message is JSON in the AI SDK's shape
///   (`role` system / user / assistant / tool; `content` a string or parts: `text`,
///   `reasoning`, `tool-call`, `tool-result`).
///
/// Before this, Deck had no reader for Cursor and guessed the conversation from the terminal
/// screen, which mixed prompts, answers and the input box.
extension DeckLocalTrackAReader {
    /// What a Cursor tab shows.
    enum CursorTabChat: Equatable {
        /// Its chat's `store.db`.
        case store(URL)
        /// A chat the agent started but has not written yet: a new agent before its first prompt,
        /// or `/clear`, which makes the chat's folder at once and its `store.db` at the first prompt.
        /// `chat`: its folder, once the agent has made it.
        case notWritten(chat: URL?)
        case unknown
    }

    /// A Cursor tab's processes (the tab's and their descendants), and which of them are the
    /// agent itself (`isCursorAgent(arguments:)`). A process the agent started from its own bundle
    /// (a worker) is not another agent.
    static func cursorProcesses(block: DeckBlockSnapshot) -> (all: [Int32], agents: [Int32]) {
        guard block.pid > 0 else { return ([], []) }
        let all = [block.pid] + descendantPIDs(of: block.pid)
        let matching = all.filter { isCursorAgent(arguments: processArguments(pid: $0)) }
        let agents = matching.filter { pid in parentPID(pid: pid).map { !matching.contains($0) } ?? true }
        return (all, agents)
    }

    /// Whether a process is Cursor's CLI agent, from its arguments. Cursor's launcher runs
    /// `exec -a "$0" node [node flags] …/cursor-agent/versions/<v>/index.js [args]`, so argv[0] is
    /// what the user typed: `cursor-agent`, or `agent`, the name Cursor's installer also links to it.
    /// `agent` is a common name, so it counts only with Cursor's bundle among its arguments; so does
    /// a plain `node …/cursor-agent/…/index.js`.
    static func isCursorAgent(arguments: [String]) -> Bool {
        guard let exe = arguments.first else { return false }
        let name = (exe as NSString).lastPathComponent.lowercased()
        if name.contains("cursor-agent") { return true }
        guard ["agent", "node"].contains(name) else { return false }
        return arguments.dropFirst().contains(where: isCursorBundle)
    }

    /// Cursor's entry point: a `.js` file in a `cursor-agent` folder
    /// (`~/.local/share/cursor-agent/versions/2026.12.04-3564be9/index.js`).
    static func isCursorBundle(_ argument: String) -> Bool {
        let lower = argument.lowercased()
        guard !lower.hasPrefix("-"), lower.hasSuffix(".js") else { return false }
        return lower.split(separator: "/").contains("cursor-agent")
    }

    /// The chat a Cursor tab is showing: the `store.db` its agent process holds open (it does
    /// while a chat is loaded), else the newest chat this agent made for the tab's folder, else the
    /// newest chat for that folder. After `/clear` the agent holds no store open and the cleared
    /// chat was the newest store: showing it was showing the conversation just cleared.
    static func cursorChat(block: DeckBlockSnapshot, homeDir: String) -> CursorTabChat {
        let (pids, agents) = cursorProcesses(block: block)
        for pid in pids {
            if let path = openFilePaths(forPID: pid).first(where: { $0.hasSuffix("/store.db") && $0.contains("/.cursor/chats/") }) {
                return .store(URL(fileURLWithPath: path))
            }
        }
        guard !block.cwd.isEmpty else { return .unknown }
        let digest = Insecure.MD5.hash(data: Data(block.cwd.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = URL(fileURLWithPath: homeDir).appendingPathComponent(".cursor/chats/\(digest)", isDirectory: true)
        let chats = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []

        if block.exited == nil, let started = agents.compactMap(processStartTime(pid:)).min() {
            let since = started.addingTimeInterval(-2)
            let made = chats.compactMap { chat in cursorChatCreated(chat).map { (chat, $0) } }.filter { $0.1 >= since }
            if let newest = made.max(by: { $0.1 < $1.1 }) {
                let store = newest.0.appendingPathComponent("store.db")
                return FileManager.default.fileExists(atPath: store.path) ? .store(store) : .notWritten(chat: newest.0)
            }
            // Just started, no chat yet; unless it was started on an earlier chat.
            let resumes = agents.contains { processArguments(pid: $0).contains { $0 == "--resume" || $0 == "resume" } }
            if !resumes { return .notWritten(chat: nil) }
        }
        return chats
            .map { $0.appendingPathComponent("store.db") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { modified($0) < modified($1) }
            .map { .store($0) } ?? .unknown
    }

    /// When a chat was made: `meta.json`'s `createdAtMs`, else its folder's creation.
    static func cursorChatCreated(_ chat: URL) -> Date? {
        if let data = try? Data(contentsOf: chat.appendingPathComponent("meta.json")),
           let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ms = (meta["createdAtMs"] as? NSNumber)?.doubleValue {
            return Date(timeIntervalSince1970: ms / 1000)
        }
        return try? chat.resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    private static func modified(_ url: URL) -> Date {
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let dates = [url, wal].compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        return dates.max() ?? .distantPast
    }

    public static func parseCursorTranscript(at url: URL) -> [DeckTranscriptTurn]? {
        parseCursorLog(at: url)?.turns
    }

    /// The chat's latest turns, with the place of the first among all of them when there are
    /// more (`DeckStructuredTranscript.earlier_offset`).
    public static func parseCursorLog(at url: URL) -> DeckParsedLog? {
        // Cursor writes through SQLite's WAL: the log file changes before the database does.
        parsedTranscriptCache.log(parser: "cursor", files: [url, URL(fileURLWithPath: url.path + "-wal")]) {
            cursorStoreRead(at: url).log
        }
    }

    /// What Deck takes from a chat's store besides its turns: the question the agent waits on
    /// (`AskQuestion`) and the goal (`/goal`), from its messages alone.
    struct CursorStoreFacts {
        var question: DeckClaudePendingQuestion?
        var goal: DeckGoalState?
    }

    /// The chat's turns and facts, read in one pass and kept while the store and its WAL are
    /// unchanged. Each refresh of a Cursor tab used to read the whole store three times (turns,
    /// question, goal), and twice more when nothing had changed.
    static func cursorStoreRead(at url: URL) -> (log: DeckParsedLog?, facts: CursorStoreFacts) {
        let key = url.path
        if let hit = cursorStoreReads.hit(key) { return hit }
        var stamps = DeckFolderStamps()
        stamps.add(url.path)
        stamps.add(url.path + "-wal")
        let read: (log: DeckParsedLog?, facts: CursorStoreFacts)
        if let records = cursorChatMemory.records(at: url) {
            let folded = cursorChatMemory.fold(at: url, ids: records.map(\.id), messages: records.map(\.message))
            let all = folded.turns
            let kept = Array(all.suffix(maxReturnedTurns))
            let log = all.isEmpty ? nil : DeckParsedLog(turns: kept, earlierOffset: kept.count < all.count ? kept[0].logOffset : nil)
            var goal = folded.goal
            if let updateID = folded.lostGoalUpdate, let objective = cursorGoalObjectives.objective(at: url, before: updateID) {
                goal?.objective = objective
            }
            read = (log, CursorStoreFacts(question: folded.question, goal: goal))
        } else {
            read = (nil, CursorStoreFacts(question: nil, goal: DeckGoalParser.goal(inCursorMessages: [])))
        }
        cursorStoreReads.store(key, read, stamps: stamps)
        return read
    }

    private static let cursorStoreReads = DeckStampedCache<(log: DeckParsedLog?, facts: CursorStoreFacts)>(maxEntries: 8)
    static let cursorChatMemory = CursorChatMemory()
    static let cursorGoalObjectives = CursorGoalObjectives()

    /// The objective of a goal whose `CreateGoal` the chat's root no longer lists. Cursor
    /// summarises a long chat into a new root that drops the older messages, `CreateGoal` among
    /// them, while the store keeps their blobs; a later `UpdateGoal` names only a status. Looked
    /// up once per such `UpdateGoal` (the store's blobs never change) and kept, found or not.
    final class CursorGoalObjectives: @unchecked Sendable {
        private let lock = NSLock()
        private var found: [String: String?] = [:]
        private var order: [String] = []
        /// Stores searched (tests and measurements).
        private(set) var lookups = 0

        func forget() { lock.withLock { found.removeAll(); order.removeAll() } }

        /// The objective of the last `CreateGoal` stored before the message `updateID`.
        func objective(at url: URL, before updateID: String) -> String? {
            let key = url.path + "\n" + updateID
            if let hit = lock.withLock({ found[key] }) { return hit }
            let objective = DeckLocalTrackAReader.cursorStoredGoalObjective(at: url, before: updateID)
            lock.withLock {
                lookups += 1
                if found.updateValue(objective, forKey: key) == nil { order.append(key) }
                while order.count > 16 { found.removeValue(forKey: order.removeFirst()) }
            }
            return objective
        }
    }

    /// The objective of the newest `CreateGoal` among the store's blobs written before the
    /// message `updateID` (blobs are rows in the order Cursor wrote them), whether or not the
    /// chat's root still lists it. Walks back from that row and stops at the first match.
    static func cursorStoredGoalObjective(at url: URL, before updateID: String) -> String? {
        withCursorDatabase(url) { db -> String? in
            var bound = Int64.max
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT rowid FROM blobs WHERE id = ?1", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, updateID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                if sqlite3_step(stmt) == SQLITE_ROW { bound = sqlite3_column_int64(stmt, 0) }
            }
            sqlite3_finalize(stmt)
            stmt = nil
            let sql = "SELECT data FROM blobs WHERE rowid < ?1 AND instr(data, CAST('CreateGoal' AS BLOB)) > 0 ORDER BY rowid DESC"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, bound)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                guard data.first == UInt8(ascii: "{"),
                      let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      message["role"] as? String == "assistant",
                      let parts = message["content"] as? [[String: Any]] else { continue }
                for part in parts.reversed() where part["type"] as? String == "tool-call" {
                    guard let (name, args) = DeckGoalParser.unwrapGoalTool(part), name == "CreateGoal" else { continue }
                    let objective = (args["objective"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !objective.isEmpty { return objective }
                }
            }
            return nil
        } ?? nil
    }

    /// What was read of each chat: its messages by blob id (blobs are named by their content, so a
    /// message read once never changes), and the turns its messages made, in order. A change of
    /// the store reads only the blobs not read before and folds only the messages added after the
    /// ones already folded; a chat whose earlier messages changed (Cursor summarised them) is
    /// folded again from its first message, from the messages kept.
    final class CursorChatMemory: @unchecked Sendable {
        private struct Chat {
            var messages: [String: [String: Any]] = [:]
            var foldedIDs: [String] = []
            var state = Folds()
            var used: UInt64 = 0
        }

        /// The turns, the pending question (`DeckCursorQuestion.fold`) and the goal
        /// (`DeckGoalParser.fold`) after the messages folded so far.
        struct Folds {
            var turns = CursorFoldState()
            var question: DeckClaudePendingQuestion?
            var goal = DeckGoalParser.CursorGoalFold()
            /// The message whose `UpdateGoal` made the goal with no goal tool call folded before
            /// it (`CursorGoalFold.objectiveLost`).
            var lostGoalUpdate: String?
        }
        private let lock = NSLock()
        private var chats: [String: Chat] = [:]
        private var clock: UInt64 = 0
        /// Blobs read from a store and messages folded (tests and measurements).
        private(set) var blobsRead = 0
        private(set) var messagesFolded = 0

        func forget() { lock.withLock { chats.removeAll() } }

        /// `cursorMessageRecords`, reading only the blobs not read before.
        func records(at url: URL) -> [(id: String, message: [String: Any])]? {
            let known = lock.withLock { chats[url.path]?.messages ?? [:] }
            var fresh = 0
            let records = cursorMessageRecords(at: url, known: { id in
                if let message = known[id] { return message }
                fresh += 1
                return nil
            })
            lock.withLock {
                blobsRead += fresh
                clock &+= 1
                var chat = chats[url.path] ?? Chat()
                if let records {
                    chat.messages = Dictionary(records.map { ($0.id, $0.message) }, uniquingKeysWith: { first, _ in first })
                }
                chat.used = clock
                chats[url.path] = chat
                if chats.count > 8, let oldest = chats.min(by: { $0.value.used < $1.value.used })?.key {
                    chats.removeValue(forKey: oldest)
                }
            }
            return records
        }

        /// Every turn of the chat, as `cursorTurns(from:blobIDs:storePath:limit: nil)` makes them,
        /// and the question and goal its messages leave, as `pendingQuestion(inCursorMessages:)`
        /// and `goal(inCursorMessages:)` give them: only the messages after those folded before.
        func fold(at url: URL, ids: [String], messages: [[String: Any]])
            -> (turns: [DeckTranscriptTurn], question: DeckClaudePendingQuestion?, goal: DeckGoalState?, lostGoalUpdate: String?) {
            let kept = lock.withLock { chats[url.path].map { ($0.foldedIDs, $0.state) } }
            var state = Folds()
            var from = 0
            if let (foldedIDs, foldedState) = kept, foldedIDs.count <= ids.count, ids.starts(with: foldedIDs) {
                state = foldedState
                from = foldedIDs.count
            }
            for offset in from..<messages.count {
                foldCursorMessage(messages[offset], at: offset, blobIDs: ids, storePath: url.path, into: &state.turns)
                DeckCursorQuestion.fold(messages[offset], into: &state.question)
                let wasLost = state.goal.objectiveLost
                DeckGoalParser.fold(messages[offset], into: &state.goal)
                if !state.goal.objectiveLost {
                    state.lostGoalUpdate = nil
                } else if !wasLost {
                    state.lostGoalUpdate = offset < ids.count ? ids[offset] : nil
                }
            }
            lock.withLock {
                messagesFolded += messages.count - from
                if chats[url.path] != nil {
                    chats[url.path]?.foldedIDs = ids
                    chats[url.path]?.state = state
                }
            }
            return (state.turns.turns, state.question, state.goal.goal, state.goal.goal == nil ? nil : state.lostGoalUpdate)
        }

        /// Every turn of the chat (`fold`).
        func turns(at url: URL, ids: [String], messages: [[String: Any]]) -> [DeckTranscriptTurn] {
            fold(at: url, ids: ids, messages: messages).turns
        }
    }

    /// Every turn of the chat before the one at place `before` (its `logOffset`): the chat is
    /// read whole anyway, so the rest of it at once.
    static func earlierCursorTurns(at url: URL, before: Int) -> DeckParsedLog? {
        guard let all = allCursorTurns(at: url) else { return nil }
        return DeckParsedLog(turns: all.filter { ($0.logOffset ?? 0) < before }, earlierOffset: nil)
    }

    private static func allCursorTurns(at url: URL) -> [DeckTranscriptTurn]? {
        guard let records = cursorMessageRecords(at: url) else { return nil }
        return cursorTurns(from: records.map(\.message), blobIDs: records.map(\.id), storePath: url.path, limit: nil)
    }

    /// The messages the chat's root lists, in order.
    static func cursorMessages(at url: URL) -> [[String: Any]]? {
        cursorMessageRecords(at: url)?.map(\.message)
    }

    /// The messages the chat's root lists, in order, with the id of the blob each is.
    /// - Parameter known: a message already read, by its blob id (not read again).
    static func cursorMessageRecords(at url: URL, known: (String) -> [String: Any]? = { _ in nil }) -> [(id: String, message: [String: Any])]? {
        withCursorStore(url) { blob in
            guard let metaHex = blob("SELECT value FROM meta WHERE key = '0'", nil),
                  let metaJSON = Data(hexString: String(decoding: metaHex, as: UTF8.self)),
                  let meta = try? JSONSerialization.jsonObject(with: metaJSON) as? [String: Any],
                  let rootID = meta["latestRootBlobId"] as? String,
                  let root = blob("SELECT data FROM blobs WHERE id = ?1", rootID) else { return nil }
            return cursorRootMessageIDs(root).compactMap { id in
                if let message = known(id) { return (id, message) }
                guard let data = blob("SELECT data FROM blobs WHERE id = ?1", id), data.first == UInt8(ascii: "{"),
                      let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return (id, message)
            }
        } ?? nil
    }

    /// Runs `body` with a reader of the chat's SQLite rows, the store opened read-only.
    private static func withCursorStore<T>(_ url: URL, _ body: (_ blob: (String, String?) -> Data?) -> T) -> T? {
        withCursorDatabase(url) { db in
            func blob(_ sql: String, _ arg: String?) -> Data? {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
                defer { sqlite3_finalize(stmt) }
                if let arg { sqlite3_bind_text(stmt, 1, arg, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
                return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            }
            return body(blob)
        }
    }

    /// Runs `body` with the chat's SQLite database, opened read-only.
    private static func withCursorDatabase<T>(_ url: URL, _ body: (OpaquePointer?) -> T) -> T? {
        var db: OpaquePointer?
        // A chat its agent has closed has no `-wal` / `-shm` beside it, and a WAL database opened
        // read-only cannot make them: open it as a file nothing writes to.
        let closed = !FileManager.default.fileExists(atPath: url.path + "-wal")
        let target = closed ? "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path) + "?immutable=1" : url.path
        guard sqlite3_open_v2(target, &db, SQLITE_OPEN_READONLY | (closed ? SQLITE_OPEN_URI : 0), nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        return body(db)
    }

    // MARK: Images

    /// The bytes of an image a user message carried: a pasted image is an AI SDK image part,
    /// `{"type": "image", "image": {"__type": "Uint8Array", "hex": "ffd8…"}, "mimeType": "image/jpeg"}`
    /// (Cursor CLI serialises a `Uint8Array` as hex), the prompt's text naming it "[Image #1]".
    /// Base64 and data URLs, and `file` parts of an image type, are read too.
    static func cursorImageBytes(_ part: [String: Any]) -> (data: Data, mediaType: String?)? {
        let mediaType = (part["mimeType"] ?? part["mediaType"]) as? String
        guard cursorIsImagePart(part), let payload = part["image"] ?? part["data"] else { return nil }
        if let object = payload as? [String: Any] {
            if let hex = object["hex"] as? String, let data = Data(hexString: hex) { return (data, mediaType) }
            // `Buffer.toJSON()`: `{"type": "Buffer", "data": [255, 216, …]}`.
            if let bytes = object["data"] as? [Int] { return (Data(bytes.map { UInt8(truncatingIfNeeded: $0) }), mediaType) }
            return nil
        }
        guard let text = payload as? String else { return nil }
        if text.hasPrefix("data:"), let comma = text.firstIndex(of: ","),
           text[..<comma].hasSuffix(";base64"), let data = Data(base64Encoded: String(text[text.index(after: comma)...])) {
            let header = text[text.index(text.startIndex, offsetBy: 5)..<comma].dropLast(7)
            return (data, header.isEmpty ? mediaType : String(header))
        }
        return Data(base64Encoded: text).map { ($0, mediaType) }
    }

    /// The bytes of the `part`th image of the message stored as blob `blobID`: read again when
    /// the image is shown, so the conversation keeps no copy of them.
    static func cursorImageData(store path: String, blobID: String, part: Int) -> Data? {
        withCursorStore(URL(fileURLWithPath: path)) { blob -> Data? in
            guard let data = blob("SELECT data FROM blobs WHERE id = ?1", blobID),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let parts = message["content"] as? [[String: Any]] else { return nil }
            let images = parts.filter(cursorIsImagePart)
            return part < images.count ? cursorImageBytes(images[part])?.data : nil
        } ?? nil
    }

    /// The images of a user message, found in the store at `storePath` as blob `blobID`.
    static func cursorUserImages(_ parts: [[String: Any]], blobID: String?, storePath: String?) -> [DeckTurnImage] {
        let imageParts = parts.filter(cursorIsImagePart)
        return imageParts.enumerated().compactMap { index, part -> DeckTurnImage? in
            if let blobID, let storePath {
                return DeckTurnImages.shared.image(cursorStore: storePath, blobID: blobID, part: index) { cursorImageBytes(part) }
            }
            return cursorImageBytes(part).flatMap { DeckTurnImages.shared.image(data: $0.data, mediaType: $0.mediaType) }
        }
    }

    static func cursorIsImagePart(_ part: [String: Any]) -> Bool {
        switch part["type"] as? String {
        case "image": return true
        case "file": return ((part["mimeType"] ?? part["mediaType"]) as? String)?.hasPrefix("image/") == true
        default: return false
        }
    }

    /// Field 1 of the root record: 32-byte message ids, as hex, in order.
    /// The bytes as lowercase hex, two digits each (what `String(format: "%02x")` per byte joined
    /// gives, without a formatted string per byte: a chat's root lists every message's id, and
    /// each read of the chat made them all again).
    static func lowercaseHex(_ bytes: ArraySlice<UInt8>) -> String {
        let digits: StaticString = "0123456789abcdef"
        return String(unsafeUninitializedCapacity: bytes.count * 2) { buffer in
            digits.withUTF8Buffer { hex in
                var at = 0
                for byte in bytes {
                    buffer[at] = hex[Int(byte >> 4)]
                    buffer[at + 1] = hex[Int(byte & 0x0F)]
                    at += 2
                }
                return at
            }
        }
    }

    static func cursorRootMessageIDs(_ root: Data) -> [String] {
        let bytes = [UInt8](root)
        var index = 0
        var ids: [String] = []
        func varint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        while index < bytes.count {
            guard let key = varint() else { break }
            switch key & 7 {
            case 0: guard varint() != nil else { return ids }
            case 1: index += 8
            case 5: index += 4
            case 2:
                guard let length = varint(), index + Int(length) <= bytes.count else { return ids }
                if key >> 3 == 1, length == 32 {
                    ids.append(lowercaseHex(bytes[index..<index + 32]))
                }
                index += Int(length)
            default: return ids
            }
        }
        return ids
    }

    /// Turns from Cursor's messages: the user's own words (inside `<user_query>`), and each
    /// answer with its reasoning, tool calls (shown like Claude Code's) and their results.
    /// Reasoning that is a step's narration (`reasoningIsNarration`: Gemini's thought summaries)
    /// is a remark between the calls; other reasoning is a thought among them.
    /// The latest `limit` of them (all for nil); each turn's `logOffset` is the place of its
    /// first message in the chat.
    static func cursorTurns(
        from messages: [[String: Any]], blobIDs: [String]? = nil, storePath: String? = nil, limit: Int? = maxReturnedTurns
    ) -> [DeckTranscriptTurn]? {
        var state = CursorFoldState()
        for (offset, message) in messages.enumerated() {
            foldCursorMessage(message, at: offset, blobIDs: blobIDs, storePath: storePath, into: &state)
        }
        let turns = state.turns
        guard !turns.isEmpty else { return nil }
        return limit.map { Array(turns.suffix($0)) } ?? turns
    }

    /// What `cursorTurns` carries from one message to the next.
    struct CursorFoldState {
        var turns: [DeckTranscriptTurn] = []
        var seq = 0
    }

    /// One message of the chat, the one at place `offset`, folded into the turns so far.
    static func foldCursorMessage(_ message: [String: Any], at offset: Int, blobIDs: [String]?, storePath: String?,
                                  into state: inout CursorFoldState) {
        func parts(_ message: [String: Any]) -> [[String: Any]] {
            if let text = message["content"] as? String { return [["type": "text", "text": text]] }
            return message["content"] as? [[String: Any]] ?? []
        }
        defer {
            var index = state.turns.count - 1
            while index >= 0, state.turns[index].logOffset == nil {
                state.turns[index].logOffset = offset
                index -= 1
            }
        }
        switch message["role"] as? String {
        case "user":
            let content = parts(message)
            let raw = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
            guard let text = cursorUserQuery(raw) else { return }
            state.seq += 1
            let blobID = blobIDs.flatMap { offset < $0.count ? $0[offset] : nil }
            let images = cursorUserImages(content, blobID: blobID, storePath: storePath)
            state.turns.append(DeckTranscriptTurn(id: "cursor-u-\(state.seq)", kind: .user, text: truncateMessage(text), images: images))

        case "assistant":
            // One message is one step of the model: its reasoning, its words, its calls.
            let content = parts(message)
            let model = content.lazy.compactMap { part in
                ((part["providerOptions"] as? [String: Any])?["cursor"] as? [String: Any])?["modelName"] as? String
            }.first
            let saysSomething = content.contains { part in
                part["type"] as? String == "text"
                    && !(part["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            var steps: [DeckTimelineStep] = []
            for part in content {
                switch part["type"] as? String {
                case "reasoning":
                    // Hidden reasoning comes empty, with only a signature.
                    let text = (part["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    state.seq += 1
                    if reasoningIsNarration(text, model: model, stepHasText: saysSomething) {
                        // A summary of what it is doing, and all it says in this step: shown
                        // whole between the calls, as Claude's remarks are.
                        steps.append(DeckTimelineStep(id: "cursor-step-\(state.seq)", kind: .commentary, text: truncateMessage(text)))
                    } else {
                        steps.append(DeckTimelineStep(id: "cursor-step-\(state.seq)", kind: .thinking, text: truncate(text, maxChars: 2400)))
                    }
                case "text":
                    let text = (part["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    state.seq += 1
                    steps.append(DeckTimelineStep(id: "cursor-step-\(state.seq)", kind: .text, text: truncateMessage(text)))
                case "tool-call":
                    state.seq += 1
                    let name = part["toolName"] as? String ?? "tool"
                    steps.append(DeckTimelineStep(
                        id: "cursor-step-\(state.seq)",
                        kind: .tool,
                        tool: cursorTool(name: name, args: part["args"] as? [String: Any] ?? [:]),
                        itemID: part["toolCallId"] as? String ?? "cursor-call-\(state.seq)"
                    ))
                default:
                    break
                }
            }
            appendOrMergeAssistantSteps(steps, prefix: "cursor", seq: &state.seq, into: &state.turns)

        case "tool":
            for part in parts(message) where part["type"] as? String == "tool-result" {
                guard let callID = part["toolCallId"] as? String else { continue }
                let result = part["result"]
                let text = (result as? String)
                    ?? (result.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                        .map { String(decoding: $0, as: UTF8.self) } ?? "")
                attachCursorResult(callID: callID, toolName: part["toolName"] as? String ?? "", text: text, to: &state.turns)
            }

        default:
            break
        }
    }

    /// What the user typed: the `<user_query>` blocks. Messages without one are context Cursor
    /// adds (`<user_info>`, a summary of earlier conversation) and are not shown. Nor is a
    /// `<system_notification>` (a background shell or subagent finished): Cursor adds its own
    /// `<user_query>` to it ("Briefly inform the user about the task result…", "The beginning of
    /// the above subagent result is already visible to the user…"), which the user never typed.
    static func cursorUserQuery(_ raw: String) -> String? {
        if raw.contains("<system_notification>") { return nil }
        var queries: [String] = []
        var rest = raw[...]
        while let open = rest.range(of: "<user_query>"), let close = rest.range(of: "</user_query>", range: open.upperBound..<rest.endIndex) {
            queries.append(rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[close.upperBound...]
        }
        let text = queries.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    /// Parses Cursor CLI's live queued-message banner (`queued-message-banner.tsx`:
    /// `┌─ follow-ups ───┐` with `○ <msg>` rows, or `› <edited>` while editing).
    /// Returns `nil` when no live follow-ups banner is mounted on screen.
    static func cursorQueuedMessages(onScreen screen: String) -> [String]? {
        guard !screen.isEmpty else { return nil }
        let plain = DeckTranscriptFallback.stripANSI(screen)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let allLines = plain.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let window = Array(allLines.suffix(45))
        guard !window.isEmpty else { return nil }

        // Locate the bottom-most `┌─ follow-ups` header line.
        var headerIndex: Int?
        for idx in stride(from: window.count - 1, through: 0, by: -1) {
            let trimmed = window[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("┌"), trimmed.lowercased().contains("follow-ups") {
                headerIndex = idx
                break
            }
        }
        guard let start = headerIndex else { return nil }

        var messages: [String] = []
        var closed = false
        for idx in (start + 1)..<window.count {
            let trimmed = window[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("└") {
                closed = true
                break
            }
            guard trimmed.hasPrefix("│") else { break }
            var inner = String(trimmed.dropFirst())
            if inner.hasSuffix("│") { inner.removeLast() }
            // Strip the single space of padding Cursor puts inside `│ ... │`.
            if inner.hasPrefix(" ") { inner.removeFirst() }
            if inner.hasSuffix(" ") { inner.removeLast() }
            let clean = inner.trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }

            // Skip the footer tip row (`enter send now · ↑ select/edit · esc cancel`, `↑ to edit`,
            // `editing · enter done · esc close`, `+N more lines · ...`).
            let lower = clean.lowercased()
            if lower.contains("↑ select/edit")
                || lower == "↑ to edit"
                || lower.contains("· ↑ to edit")
                || lower.contains("editing · enter done")
                || lower.contains("enter send now")
                || lower.contains("enter steer")
                || lower.contains("enter interrupt and send") {
                continue
            }

            if clean.hasPrefix("○ ") || clean.hasPrefix("› ") {
                var body = String(clean.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if body.hasSuffix(" · steering") {
                    body = String(body.dropLast(" · steering".count)).trimmingCharacters(in: .whitespaces)
                }
                if !body.isEmpty {
                    messages.append(body)
                }
            } else if !messages.isEmpty {
                // Wrapped continuation line (`│   <rest> │`) of the current queued message.
                var extra = clean
                if extra.hasSuffix(" · steering") {
                    extra = String(extra.dropLast(" · steering".count)).trimmingCharacters(in: .whitespaces)
                }
                if !extra.isEmpty {
                    let prev = messages[messages.count - 1]
                    let sep = shouldJoinCursorLinesWithoutSpace(prev, extra) ? "" : " "
                    messages[messages.count - 1] = prev + sep + extra
                }
            }
        }
        guard closed, !messages.isEmpty else { return nil }
        return messages
    }

    private static func shouldJoinCursorLinesWithoutSpace(_ lhs: String, _ rhs: String) -> Bool {
        guard let last = lhs.unicodeScalars.last, let first = rhs.unicodeScalars.first else { return false }
        let isCJK: (UnicodeScalar) -> Bool = { s in
            (0x4E00...0x9FFF).contains(s.value)
                || (0x3000...0x303F).contains(s.value)
                || (0xFF00...0xFFEF).contains(s.value)
        }
        return isCJK(last) || isCJK(first)
    }

    /// The prompts typed into a live Cursor agent that its chat does not have yet, as user turns
    /// to show after `turns` (the chat's, read from its store).
    ///
    /// When Cursor's live `┌─ follow-ups ───┐` banner is visible on `screen`, those messages are
    /// authoritative for the queued list (reflecting inline edits and deletions made via `↑` in
    /// Cursor's terminal, which never rewrites `prompt_history.json`) and are tagged with
    /// `DeckPendingPrompt.terminalQueuedIDPrefix` so Deck displays the "排队中" badge.
    static func cursorTypedPrompts(
        chat: URL,
        turns: [DeckTranscriptTurn],
        agentStarted: Date,
        screen: String = "",
        isWorking: Bool = false
    ) -> [DeckTranscriptTurn] {
        let pastes = cursorPastes(chat: chat)
        let screenQueued = cursorQueuedMessages(onScreen: screen)

        if let screenQueued, !screenQueued.isEmpty {
            var out: [DeckTranscriptTurn] = []
            // If this is a brand-new chat with no turns written to `store.db` yet, keep the
            // active first prompt from `prompt_history.json` ahead of the live queued follow-ups.
            if turns.isEmpty,
               let history = cursorRecentPromptHistory(chat: chat, agentStarted: agentStarted) {
                let firstActive = history.reversed()
                    .filter { !cursorIsCommand($0) }
                    .map { cursorExpandingPastes($0, pastes: pastes).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { text in
                        !text.isEmpty && !screenQueued.contains { q in
                            cursorPrompt(text, pastes: pastes, matches: q) || q.hasPrefix(String(text.prefix(24)))
                        }
                    }
                if let firstActive {
                    out.append(DeckTranscriptTurn(
                        id: "cursor-typed-\(stableHash(firstActive))",
                        kind: .user,
                        text: truncateMessage(firstActive)
                    ))
                }
            }
            for (idx, rawQueued) in screenQueued.enumerated() {
                let expanded = cursorExpandingPastes(rawQueued, pastes: pastes).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !expanded.isEmpty else { continue }
                out.append(DeckTranscriptTurn(
                    id: "\(DeckPendingPrompt.terminalQueuedIDPrefix)cursor-\(idx)-\(stableHash(expanded))",
                    kind: .user,
                    text: truncateMessage(expanded)
                ))
            }
            return out
        }

        guard let history = cursorRecentPromptHistory(chat: chat, agentStarted: agentStarted) else { return [] }
        let unwritten: ArraySlice<String>
        if let last = turns.last(where: { $0.kind == .user }) {
            guard let index = history.firstIndex(where: { cursorPrompt($0, pastes: pastes, matches: last.text) }), index > 0 else { return [] }
            unwritten = history[..<index]
        } else if turns.isEmpty {
            // A chat with nothing written yet: every prompt in its list is on its way.
            unwritten = history[...]
        } else {
            return []
        }
        let filtered = Array(unwritten.reversed().filter { !cursorIsCommand($0) }.suffix(3))
        let hasScreen = !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // If we have a live terminal screen with NO `┌─ follow-ups` banner while working, any
        // previously queued prompts were either cancelled or already folded; only at most the
        // newest single prompt could be an active in-flight turn not yet flushed to `store.db`.
        let effective: [String]
        if hasScreen && isWorking && !turns.isEmpty && filtered.count > 1 {
            effective = Array(filtered.suffix(1))
        } else {
            effective = filtered
        }
        // When `store.db` already has turns (and especially while working), unwritten prompts
        // behind the running turn are queued unless a live screen explicitly shows no follow-ups box.
        let treatAsQueued = !turns.isEmpty && (!hasScreen || isWorking && effective.count > 1)
        return effective.enumerated().compactMap { idx, typed in
            let text = cursorExpandingPastes(typed, pastes: pastes).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let id = treatAsQueued
                ? "\(DeckPendingPrompt.terminalQueuedIDPrefix)cursor-\(idx)-\(stableHash(typed))"
                : "cursor-typed-\(stableHash(typed))"
            return DeckTranscriptTurn(id: id, kind: .user, text: truncateMessage(text))
        }
    }

    private static func cursorRecentPromptHistory(chat: URL, agentStarted: Date) -> [String]? {
        let historyURL = chat.appendingPathComponent("prompt_history.json")
        guard let modified = try? historyURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              modified >= agentStarted,
              let data = try? Data(contentsOf: historyURL),
              let history = (try? JSONSerialization.jsonObject(with: data)) as? [String],
              !history.isEmpty else { return nil }
        return history
    }

    /// `pasted_text.json`: `{"entries": {"1": "<the text pasted as [Pasted text #1 …]>"}}`.
    private static func cursorPastes(chat: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: chat.appendingPathComponent("pasted_text.json")),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return json["entries"] as? [String: String] ?? [:]
    }

    private static let cursorPlaceholder = try! NSRegularExpression(pattern: #"\[(?:Pasted text #(\d+)[^\]]*|Image #\d+)\]"#)

    /// The text typed with each paste Cursor knows put back in place of its "[Pasted text #N …]".
    static func cursorExpandingPastes(_ typed: String, pastes: [String: String]) -> String {
        var out = typed
        let matches = cursorPlaceholder.matches(in: typed, range: NSRange(typed.startIndex..., in: typed))
        for match in matches.reversed() {
            guard let numberRange = Range(match.range(at: 1), in: typed), let pasted = pastes[String(typed[numberRange])],
                  let whole = Range(match.range, in: out) else { continue }
            out.replaceSubrange(whole, with: pasted)
        }
        return out
    }

    /// Whether a prompt of the history is the chat's prompt `stored` (its `<user_query>`, cut at
    /// 4000 characters by the reader). A paste the history does not spell out matches on the text
    /// before it. Cursor keeps an image's "[Image #1]" in the prompt it stores, so a prompt that
    /// starts with one (a pasted screenshot, then the question) is compared whole: an empty text
    /// before it was a prefix of every prompt, which hid the prompts typed after the image one.
    static func cursorPrompt(_ typed: String, pastes: [String: String], matches stored: String) -> Bool {
        func words(_ text: Substring) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let expanded = cursorExpandingPastes(typed, pastes: pastes)
        let have = words(stored[...])
        let want = words(expanded[...])
        if want == have { return true }
        if let token = cursorPlaceholder.firstMatch(in: expanded, range: NSRange(expanded.startIndex..., in: expanded)),
           let range = Range(token.range, in: expanded) {
            let before = words(expanded[..<range.lowerBound])
            return !before.isEmpty && have.hasPrefix(before)
        }
        // Either side cut short: the same beginning, long enough to be the same prompt.
        let length = 2000
        return want.count >= length && have.count >= length && want.prefix(length) == have.prefix(length)
    }

    /// A slash command (`/model`, `/rename x`): the agent acts on it, the chat never has it. A
    /// prompt that starts with a path (`/Users/…/a.md 看一下`) or `/goal <objective>` is a prompt.
    static func cursorIsCommand(_ typed: String) -> Bool {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        let name = trimmed.dropFirst().prefix { !$0.isWhitespace }
        if name.lowercased() == "goal" {
            let rest = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return false }
        }
        return !name.isEmpty && !name.contains("/")
    }

    /// FNV-1a: an id that stays the same from one read to the next (Swift's `hashValue` does not
    /// across launches, and needs not within one).
    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// Cursor's tools in the shape Deck shows Claude Code's: Shell as Bash, StrReplace as Edit
    /// with its diff, Write with the new file, TodoWrite as a to-do list.
    static func cursorTool(name: String, args: [String: Any]) -> DeckToolSummary {
        var input = args
        let claudeName: String
        switch name {
        case "Shell": claudeName = "Bash"
        case "Read":
            claudeName = "Read"
            input["file_path"] = args["path"]
        case "StrReplace":
            claudeName = "Edit"
            input["file_path"] = args["path"]
        case "Write":
            claudeName = "Write"
            input["file_path"] = args["path"]
            input["content"] = args["contents"]
        case "Glob":
            claudeName = "Glob"
            input["pattern"] = args["glob_pattern"]
            input["path"] = args["target_directory"]
        case "WebSearch":
            claudeName = "WebSearch"
            input["query"] = args["search_term"]
        case "AwaitShell":
            var tool = DeckToolSummary(name: "AwaitShell", detail: "等待命令输出")
            if let ms = args["block_until_ms"] as? Int { tool.resultSummary = "\(ms / 1000)s" }
            return tool
        case "CreateGoal":
            let obj = (args["objective"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return DeckToolSummary(name: "Goal", detail: obj.isEmpty ? "创建目标" : truncate(obj, maxChars: 140))
        case "UpdateGoal":
            let st = (args["status"] as? String)?.lowercased() ?? ""
            return DeckToolSummary(name: "Goal", detail: st == "complete" ? "目标已完成" : "恢复目标")
        case "CallDynamicTool":
            if let innerName = args["toolName"] as? String {
                let innerArgs = (args["arguments"] as? [String: Any]) ?? [:]
                if innerName == "CreateGoal" || innerName == "UpdateGoal" || innerName == "TodoWrite" {
                    return cursorTool(name: innerName, args: innerArgs)
                }
                var summary = DeckToolSummary(name: innerName, detail: summarizeDictionaryInput(innerArgs))
                if let ns = args["namespace"] as? String, !ns.isEmpty, ns != "cursor" {
                    summary.detail = summary.detail.isEmpty ? ns : "\(ns) · \(summary.detail)"
                }
                return summary
            }
            claudeName = name
        default: claudeName = name
        }
        return DeckClaudeTools.summary(name: claudeName, input: input, cwd: nil)
    }

    private static func attachCursorResult(callID: String, toolName: String, text: String, to turns: inout [DeckTranscriptTurn]) {
        for t in turns.indices.reversed() where turns[t].kind == .assistant {
            guard let s = turns[t].steps.lastIndex(where: { $0.itemID == callID }),
                  var tool = turns[t].steps[s].tool else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if toolName == "Shell" || tool.name == "Bash" {
                let shell = cursorShellResult(trimmed)
                tool.exitCode = shell.exitCode
                tool.durationMs = shell.durationMs
                if let code = shell.exitCode, code != 0 { tool.isError = true }
                if !shell.output.isEmpty { tool.output = truncate(shell.output, maxChars: 2400) }
            } else if toolName == "TodoWrite" || tool.todos != nil {
                // The result repeats the list the call already shows.
            } else if !trimmed.isEmpty {
                if trimmed.hasPrefix("Error:") { tool.isError = true }
                tool.output = truncate(trimmed, maxChars: 2400)
            }
            turns[t].steps[s].tool = tool
            if let i = turns[t].tools.firstIndex(where: { $0.id == tool.id }) { turns[t].tools[i] = tool }
            return
        }
    }

    /// `Exit code: 1\n\nCommand output:\n\n```\n…\n```\n\nCommand completed in 721 ms.…`
    static func cursorShellResult(_ text: String) -> (exitCode: Int?, output: String, durationMs: Int?) {
        var exitCode: Int?
        if let range = text.range(of: "Exit code: ") {
            exitCode = Int(text[range.upperBound...].prefix { $0.isNumber || $0 == "-" })
        }
        var output = text
        if let start = text.range(of: "Command output:") {
            let after = text[start.upperBound...]
            if let open = after.range(of: "```"), let close = after.range(of: "```", options: .backwards), open.upperBound <= close.lowerBound {
                output = String(after[open.upperBound..<close.lowerBound])
            } else {
                output = String(after)
            }
        }
        var duration: Int?
        if let range = text.range(of: "Command completed in ") {
            duration = Int(text[range.upperBound...].prefix { $0.isNumber })
        }
        return (exitCode, output.trimmingCharacters(in: .whitespacesAndNewlines), duration)
    }
}

extension Data {
    /// Bytes from a hex string; nil when it is not hex.
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo)
            i += 2
        }
        self.init(bytes)
    }
}
