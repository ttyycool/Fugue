import Foundation
import FugueCodingAgents

/// The agents a scheduled task or a Feishu session can start. Raw values are persisted, so they
/// stay as they are.
enum FeishuLauncherAgent: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex
    case traex
    case claude
    case antigravity
    case cursor

    var id: String { rawValue }

    var agent: CodingAgent {
        switch self {
        case .codex: return .codex
        case .traex: return .traex
        case .claude: return .claude
        case .antigravity: return .agy
        case .cursor: return .cursor
        }
    }

    init?(agent: CodingAgent) {
        guard let match = Self.allCases.first(where: { $0.agent == agent }) else { return nil }
        self = match
    }

    var displayName: String { agent.label }
}
