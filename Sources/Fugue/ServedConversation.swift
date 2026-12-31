import Foundation

/// The conversation of a terminal's coding agent, as its server reads it (`block.deck_transcript`).
/// The server knows which conversation the terminal holds, and it is where the agent's log is.
enum ServedConversation {
    static let feature = "deck_transcript.v1"

    /// The conversation's last part, or the one before the record at `before`. nil when the terminal
    /// runs no agent the server can read, or the server is too old to ask.
    /// Blocks on the server: call it off the main thread.
    static func read(blockID: String, from client: FugueServerClient, before: Int? = nil) -> Reply? {
        guard client.features?.contains(feature) == true else { return nil }
        var params: [String: Any] = ["block_id": blockID]
        if let before { params["before"] = before }
        guard let data = try? client.callRaw(method: "block.deck_transcript", params: params, timeout: 15),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        return before != nil || reply.isAgentsRecord ? reply : nil
    }

    /// The fields the Terminal uses; a reading holds far more.
    struct Reply: Decodable {
        struct Turn: Decodable {
            struct Tool: Decodable, Equatable { var name: String?; var detail: String? }
            struct Step: Decodable {
                /// `text`, `commentary`, `thinking` or `tool`.
                var kind: String?
                var text: String?
                var tool: Tool?
            }
            /// The turn's place in the agent's log: the same in every reading.
            var id: String
            var kind: String?
            var text: String?
            var steps: [Step]?
        }
        var agent_name: String?
        /// `track_b…` is the terminal's own screen, not the agent's record.
        var source: String?
        var turns: [Turn]
        /// Where the shown records start when the log has more before them.
        var earlier_offset: Int?

        var isAgentsRecord: Bool { source?.hasPrefix("track_b") == false }
    }
}

/// What was said in a terminal's coding agent, for find in history: the same for a terminal of
/// this Mac and of a remote host.
struct AgentHistoryText: Equatable {
    /// A reading holds the conversation's last part; this many of the parts before it are searched
    /// too.
    static let earlierParts = 2

    var agentName: String
    var turns: [Turn]

    var lines: [String] { turns.flatMap(\.lines) }

    struct Turn: Equatable {
        var id: String
        var lines: [String]
    }

    /// The parts before the last are kept from `held`, an earlier reading of the same conversation.
    /// Blocks on the server: call it off the main thread.
    static func read(blockID: String, from client: FugueServerClient, held: AgentHistoryText? = nil) -> AgentHistoryText? {
        guard let last = ServedConversation.read(blockID: blockID, from: client) else { return nil }
        var turns = last.turns.map(\.said), before = last.earlier_offset
        if let first = turns.first?.id, let held, let known = held.turns.firstIndex(where: { $0.id == first }) {
            turns = held.turns[..<known] + turns
            before = nil
        }
        for _ in 0..<earlierParts {
            guard let offset = before, let earlier = ServedConversation.read(blockID: blockID, from: client, before: offset) else { break }
            turns = earlier.turns.map(\.said) + turns
            before = earlier.earlier_offset
        }
        return AgentHistoryText(agentName: last.agent_name ?? "", turns: turns)
    }
}

extension ServedConversation.Reply.Turn {
    var said: AgentHistoryText.Turn {
        var parts: [String] = []
        for step in steps ?? [] {
            if let tool = step.tool, let name = tool.name {
                parts.append("\(name)(\(tool.detail ?? ""))")
            } else if step.kind == "text" || step.kind == "commentary", let text = step.text {
                parts.append(text)
            }
        }
        // A turn whose steps leave the answer out, and a prompt, which has none.
        if steps?.contains(where: { $0.kind == "text" }) != true, let text, !text.isEmpty { parts.append(text) }
        return AgentHistoryText.Turn(id: id, lines: parts.flatMap { $0.components(separatedBy: "\n") })
    }
}

/// The latest turn of a terminal's coding agent, for a relay packet.
struct AgentRelayConversation: Codable, Equatable, Sendable {
    struct Tool: Codable, Equatable, Sendable { var name: String; var detail: String }
    static let toolLimit = 8

    var prompt: String?
    var reply: String?
    /// The last tools it ran, oldest first.
    var recentTools: [Tool] = []

    var isEmpty: Bool { (prompt ?? "").isEmpty && (reply ?? "").isEmpty && recentTools.isEmpty }

    init(prompt: String? = nil, reply: String? = nil, recentTools: [Tool] = []) {
        self.prompt = prompt
        self.reply = reply
        self.recentTools = recentTools
    }

    init(_ served: ServedConversation.Reply) {
        let start = served.turns.lastIndex { $0.kind == "user" }
        let answers = served.turns[(start.map { $0 + 1 } ?? 0)...].filter { $0.kind == "assistant" }
        prompt = start.flatMap { served.turns[$0].text }
        let texts = answers.compactMap(\.text).filter { !$0.isEmpty }
        reply = texts.isEmpty ? nil : texts.joined(separator: "\n\n")
        recentTools = answers.flatMap { $0.steps ?? [] }.compactMap { step in
            step.tool.flatMap { tool in tool.name.map { Tool(name: $0, detail: tool.detail ?? "") } }
        }.suffix(Self.toolLimit)
    }
}
