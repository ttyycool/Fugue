import Foundation

/// What was said in a terminal's coding agent, for find in history. The pane's server reads it
/// (`block.deck_transcript`): it knows which conversation the terminal holds, and it is where the
/// agent's log is, so a remote host's terminals are searched like this Mac's.
struct AgentHistoryText: Equatable {
    static let feature = "deck_transcript.v1"
    /// A reading holds the conversation's last part; this many of the parts before it are searched
    /// too (`before`).
    static let earlierParts = 2

    var agentName: String
    var turns: [Turn]

    var lines: [String] { turns.flatMap(\.lines) }

    struct Turn: Equatable {
        /// The turn's place in the agent's log: the same in every reading.
        var id: String
        var lines: [String]
    }

    /// nil when the terminal runs no agent the server can read, or the server is too old to ask.
    /// The parts before the last are kept from `held`, an earlier reading of the same conversation.
    /// Blocks on the server: call it off the main thread.
    static func read(blockID: String, from client: FugueServerClient, held: AgentHistoryText? = nil) -> AgentHistoryText? {
        guard client.features?.contains(feature) == true else { return nil }
        func part(before: Int?) -> Reply? {
            var params: [String: Any] = ["block_id": blockID]
            if let before { params["before"] = before }
            guard let data = try? client.callRaw(method: "block.deck_transcript", params: params, timeout: 15) else { return nil }
            return try? JSONDecoder().decode(Reply.self, from: data)
        }
        guard let last = part(before: nil), last.isAgentsRecord else { return nil }
        var turns = last.turns.map(\.said), before = last.earlier_offset
        if let first = turns.first?.id, let known = held?.turns.firstIndex(where: { $0.id == first }) {
            turns = held!.turns[..<known] + turns
            before = nil
        }
        for _ in 0..<earlierParts {
            guard let offset = before, let earlier = part(before: offset) else { break }
            turns = earlier.turns.map(\.said) + turns
            before = earlier.earlier_offset
        }
        return AgentHistoryText(agentName: last.agent_name ?? "", turns: turns)
    }

    /// The reply's fields that are searched; a reading holds far more.
    struct Reply: Decodable {
        struct Turn: Decodable {
            struct Step: Decodable {
                struct Tool: Decodable { var name: String?; var detail: String? }
                var kind: String?
                var text: String?
                var tool: Tool?
            }
            var id: String
            var text: String?
            var steps: [Step]?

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
        var agent_name: String?
        /// `track_b…` is the terminal's own screen, which the find already searches.
        var source: String?
        var turns: [Turn]
        var earlier_offset: Int?

        var isAgentsRecord: Bool { source?.hasPrefix("track_b") == false }
    }
}
