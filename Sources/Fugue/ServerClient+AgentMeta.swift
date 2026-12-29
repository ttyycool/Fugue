import Foundation
import FugueCodingAgents

/// fugue-server's agent identity, conversation titles and window mute (contract C1).
let serverAgentMetaFeature = "agent_meta.v1"

extension FugueServerClient {
    /// Whether the server resolves each block's `agent` and `agent_title` and keeps each window's
    /// `muted` (`agent_meta.v1`). False until the server has answered `server.version`.
    var supportsAgentMeta: Bool { features?.contains(serverAgentMetaFeature) == true }

    /// `window.set_muted`: the server keeps the mute and tells every client
    /// (`window.muted_changed`). Off the caller's thread; errors are logged only, since the next
    /// snapshot shows what the server kept.
    func setWindowMuted(windowID: String, muted: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                _ = try self.callRaw(method: "window.set_muted", params: ["window_id": windowID, "muted": muted])
            } catch {
                NSLog("[Fugue] the server could not %@ %@: %@", muted ? "mute" : "unmute", windowID, error.localizedDescription)
            }
        }
    }
}

extension TerminalPane {
    /// The program name a pane shows for the agent the server names (icons, product names and
    /// the agent rules keyed on program names). Nil for agents Fugue has no program name of its
    /// own for (`grok`, `gemini`): their pane keeps the process's name, as before.
    static func programName(forServerAgent agent: String) -> String? {
        switch CodingAgent.parse(agent) {
        case .claude: return "claude"
        case .codex: return "codex"
        case .traex: return "traex"
        case .agy: return "agy"
        case .cursor: return "cursor-agent"
        case nil: return nil
        }
    }
}
