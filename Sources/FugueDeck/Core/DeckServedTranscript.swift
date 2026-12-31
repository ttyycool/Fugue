import Foundation

/// A conversation as the server of its host reads the agent's log (`block.deck_transcript` with
/// `have`): whole at first, then what changed against the reading this side has. A server
/// without `DeckServerFeatureName.deckTranscriptChanges` answers with the whole every time.
struct DeckServedTranscriptReply: Decodable {
    /// Nothing changed since `have`.
    var same: Bool?
    /// The reading's name, for the next `have`.
    var hash: String?
    /// The reading `patch` is against.
    var base: String?
    var transcript: DeckStructuredTranscript?
    var patch: DeckServedTranscriptPatch?
    /// The end of the terminal's screen, which changes far more often than the conversation.
    var viewport_tail: String?

    /// The conversation after this reply, `held` being the one the request named; nil when the
    /// reply is against another one.
    func transcript(after held: DeckServedTranscripts.Held?) -> DeckStructuredTranscript? {
        if let transcript { return transcript }
        guard let held, held.hash == (same == true ? hash : base) else { return nil }
        return same == true ? held.transcript : patch?.applied(to: held.transcript)
    }
}

/// A conversation against an earlier reading of it: its fields as they are now, and of each turn
/// what the earlier reading does not have (`deck_changes::patch` in the server).
struct DeckServedTranscriptPatch: Decodable {
    enum Turn: Decodable {
        /// As it was, by its id.
        case kept(String)
        /// The turn, with only its steps after the first `keep`.
        case grown(DeckTranscriptTurn, keep: Int)
        case whole(DeckTranscriptTurn)

        private enum CodingKeys: String, CodingKey { case keep }

        init(from decoder: Decoder) throws {
            if let id = try? decoder.singleValueContainer().decode(String.self) {
                self = .kept(id)
                return
            }
            let turn = try DeckTranscriptTurn(from: decoder)
            if let keep = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Int.self, forKey: .keep) {
                self = .grown(turn, keep: keep)
            } else {
                self = .whole(turn)
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case turns }

    /// The conversation's fields, its turns left out.
    var fields: DeckStructuredTranscript
    var turns: [Turn]

    init(from decoder: Decoder) throws {
        fields = try DeckStructuredTranscript(from: decoder, turns: [])
        turns = try decoder.container(keyedBy: CodingKeys.self).decode([Turn].self, forKey: .turns)
    }

    /// nil when `old` lacks a turn or a step the patch counts on.
    func applied(to old: DeckStructuredTranscript) -> DeckStructuredTranscript? {
        let before = Dictionary(old.turns.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var new = fields
        new.turns.reserveCapacity(turns.count)
        for turn in turns {
            switch turn {
            case .kept(let id):
                guard let was = before[id] else { return nil }
                new.turns.append(was)
            case .grown(var turn, let keep):
                guard let was = before[turn.id], keep <= was.steps.count else { return nil }
                turn.steps = Array(was.steps[..<keep]) + turn.steps
                turn.fillFromSteps()
                new.turns.append(turn)
            case .whole(let turn):
                new.turns.append(turn)
            }
        }
        return new
    }
}

/// What the agent runs apart from its turn, as the server lays it out for a conversation
/// (`background`): each subagent's own subagents under it, with the log each one opens to.
public struct DeckServedBackground: Codable, Equatable, Sendable {
    public struct Task: Codable, Equatable, Sendable {
        public var id: String
        public var depth: Int
        /// The subagent's log, a file of the host.
        public var log: String?
    }

    public var tasks: [Task]
}

extension DeckBackgroundWork {
    /// Its tasks in the order and at the depths the server lists them; as they are when the two do
    /// not name the same tasks.
    func laidOut(as served: DeckServedBackground) -> DeckBackgroundWork {
        let places = Dictionary(served.tasks.enumerated().map { ($1.id, (index: $0, depth: $1.depth)) }, uniquingKeysWith: { first, _ in first })
        guard Set(tasks.map(\.id)).count == tasks.count, tasks.allSatisfy({ !$0.id.isEmpty && places[$0.id] != nil }) else { return self }
        let placed = tasks.map { task -> DeckBackgroundTask in
            var task = task
            task.depth = places[task.id]?.depth ?? 0
            return task
        }
        return DeckBackgroundWork(phase: phase, tasks: placed.sorted { (places[$0.id]?.index ?? 0) < (places[$1.id]?.index ?? 0) })
    }
}

/// The conversations a server served last, as it sent them: what its next replies are against.
final class DeckServedTranscripts: @unchecked Sendable {
    struct Held {
        var hash: String
        var transcript: DeckStructuredTranscript
    }

    /// One is on screen at a time; the others are those the user goes back and forth between.
    private static let limit = 4

    private let lock = NSLock()
    private var held: [(blockID: String, reading: Held)] = []

    func reading(of blockID: String) -> Held? {
        lock.withLock { held.first { $0.blockID == blockID }?.reading }
    }

    func keep(_ transcript: DeckStructuredTranscript, hash: String?, blockID: String) {
        lock.withLock {
            held.removeAll { $0.blockID == blockID }
            guard let hash else { return }
            held.append((blockID, Held(hash: hash, transcript: transcript)))
            if held.count > Self.limit { held.removeFirst() }
        }
    }
}

extension DeckServerClient {
    /// A first reading of a long conversation is a few MB.
    private static let transcriptTimeout: TimeInterval = 20

    private func deckTranscript<Reply: Decodable>(_ params: [String: Any], as type: Reply.Type) async throws -> Reply {
        try JSONDecoder().decode(type, from: await rpcRaw(method: "block.deck_transcript", params: params, timeout: Self.transcriptTimeout))
    }

    /// The block's conversation as its server reads the agent's log: everything a row opens to
    /// (outputs, diffs, to-dos), and where the records before it start.
    public func fetchDeckTranscript(blockID: String) async throws -> DeckStructuredTranscript {
        var held = servedTranscripts.reading(of: blockID)
        while true {
            let params: [String: Any] = ["block_id": blockID, "viewport": true, "have": held?.hash ?? ""]
            let reply = try await deckTranscript(params, as: DeckServedTranscriptReply.self)
            if var transcript = reply.transcript(after: held) {
                servedTranscripts.keep(transcript, hash: reply.hash, blockID: blockID)
                if let tail = reply.viewport_tail { transcript.viewport_tail = tail }
                return transcript
            }
            guard held != nil else { throw DeckTerminalError.invalidResponse("block.deck_transcript") }
            held = nil
        }
    }

    /// The page of the block's conversation that ends where record `before` starts.
    func fetchEarlierTurns(blockID: String, before: Int) async throws -> DeckParsedLog {
        struct Page: Decodable {
            var turns: [DeckTranscriptTurn]
            var earlier_offset: Int?
        }
        let page = try await deckTranscript(["block_id": blockID, "before": before], as: Page.self)
        return DeckParsedLog(turns: page.turns, earlierOffset: page.earlier_offset)
    }

    /// What a subagent of the block's conversation did, from its log at `path` on the host.
    func fetchSubagentSteps(blockID: String, path: String) async throws -> [DeckTimelineStep] {
        struct Steps: Decodable { var steps: [DeckTimelineStep] }
        return try await deckTranscript(["block_id": blockID, "subagent": path], as: Steps.self).steps
    }

    /// That subagent's whole conversation.
    func fetchSubagent(blockID: String, path: String) async throws -> DeckSubagentReading {
        struct Meta: Decodable {
            var agentType: String?
            var description: String?
            var model: String?
            var finished: Bool?
            var parentAgentId: String?
        }
        struct Whole: Decodable {
            var turns: [DeckTranscriptTurn]
            var meta: Meta?
            var running: Bool
        }
        let whole = try await deckTranscript(["block_id": blockID, "subagent": path, "whole": true], as: Whole.self)
        let meta = whole.meta.map {
            DeckSubagentMeta(agentType: $0.agentType ?? "", description: $0.description ?? "", model: $0.model ?? "",
                             finished: $0.finished ?? false, parentAgentID: $0.parentAgentId)
        }
        return DeckSubagentReading(turns: whole.turns, meta: meta, running: whole.running)
    }
}

/// A subagent's conversation as read once.
struct DeckSubagentReading: Equatable, Sendable {
    var turns: [DeckTranscriptTurn] = []
    var meta: DeckSubagentMeta?
    /// When its log was last written, for a log on this Mac.
    var lastModified: Date?
    /// Whether it still runs, as the server of a remote host tells it.
    var running: Bool?
}

/// Where a conversation's subagent logs are: files of this Mac, or of the host whose server reads
/// them.
public struct DeckSubagentLogs: Equatable, Sendable {
    public static let thisMac = DeckSubagentLogs(client: nil, blockID: "")

    /// The host's server; nil for this Mac.
    var client: DeckServerClient?
    var blockID: String

    public static func == (a: DeckSubagentLogs, b: DeckSubagentLogs) -> Bool {
        a.client === b.client && a.blockID == b.blockID
    }

    /// Whether the log at `path` can be opened. One of a remote host is taken to be there: its
    /// server names only logs of the conversation.
    func has(_ path: String) -> Bool {
        client != nil || FileManager.default.fileExists(atPath: path)
    }

    /// What the subagent did, without its task; nil when it could not be read now.
    func steps(at path: String) async -> [DeckTimelineStep]? {
        if let client { return try? await client.fetchSubagentSteps(blockID: blockID, path: path) }
        return await read(path)?.turns.filter { $0.kind == .assistant }.flatMap(\.resolvedSteps)
    }

    func read(_ path: String) async -> DeckSubagentReading? {
        if let client { return try? await client.fetchSubagent(blockID: blockID, path: path) }
        return await Task.detached(priority: .utility) {
            let turns = DeckLocalTrackAReader.parseClaudeSubagentTranscript(at: URL(fileURLWithPath: path)) ?? []
            let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            return DeckSubagentReading(turns: turns, meta: DeckSubagentMeta.load(logPath: path), lastModified: modified)
        }.value
    }
}
