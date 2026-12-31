import Foundation

/// What the agent in a terminal runs, as its server reads it (`agent.status`,
/// `fugue_conversations::agent_status`): agy's model, reasoning level and context, from the payload agy
/// hands its `statusLine` command (`source` "statusline"), else its transcript ("transcript").
/// Never the terminal's screen, whose status line is whatever the user's command prints. For Codex,
/// the speed it runs on (`serviceTier`, `fugue_conversations::codex_speed`).
public struct DeckAgentStatus: Decodable, Equatable, Sendable {
    public struct Context: Decodable, Equatable, Sendable {
        public var used: Int?
        public var window: Int?
        /// 0...100, agy's own count (against its auto-compaction ceiling).
        public var percent: Double?
    }

    public var agent: String?
    /// As agy titles it ("Gemini Neon"), else its id without the level.
    public var model: String?
    public var effort: String?
    public var source: String?
    public var context: Context?
    /// The service tier a Codex runs on ("priority" for Fast, "default" for the standard speed).
    public var serviceTier: String?

    enum CodingKeys: String, CodingKey {
        case agent, model, effort, source, context
        case serviceTier = "service_tier"
    }

    /// Whether the model came from agy's own report of it now, which follows a switch at once.
    public var isLive: Bool { source == "statusline" }

    /// The context for the chip's ring: agy's percentage as a share of the window it implies.
    public var tokenUsage: DeckTokenUsageSnapshot? {
        guard let context else { return nil }
        let used = max(0, context.used ?? 0)
        if let percent = context.percent, percent > 0, used > 0 {
            return DeckTokenUsageSnapshot(usedTokens: used, maxTokens: Int((Double(used) * 100 / percent).rounded()), inputTokens: used)
        }
        if let percent = context.percent, let window = context.window, window > 0 {
            return DeckTokenUsageSnapshot(usedTokens: Int(Double(window) * percent / 100), maxTokens: window)
        }
        guard used > 0 else { return nil }
        return DeckTokenUsageSnapshot(usedTokens: used, maxTokens: context.window.flatMap { $0 > 0 ? $0 : nil }, inputTokens: used)
    }
}

public extension DeckServerFeatureName {
    /// `agent.status {block_id}`: agy's model, level and context, Codex's speed (`DeckAgentStatus`).
    static let agentStatus = "agent_status.v1"
}

public extension DeckServerClient {
    func fetchAgentStatus(blockID: String) async throws -> DeckAgentStatus {
        let data = try await rpcRaw(method: "agent.status", params: ["block_id": blockID], timeout: 10)
        return try JSONDecoder().decode(DeckAgentStatus.self, from: data)
    }
}
