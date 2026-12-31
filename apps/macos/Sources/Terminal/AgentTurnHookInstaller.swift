import Foundation
import FugueCodingAgents

/// Installs Fugue's turn-end hooks (`Stop`) into the agents' own hook configuration so an agent tells
/// Fugue the moment it finishes a turn, instead of Fugue inferring it from screen/transcript silence.
///
/// The hook runs `fugue block call agent_hook` inside the pane (it inherits `FUGUE_PANE` /
/// `FUGUE_SOCKET`), is a no-op outside Fugue, never blocks the agent, and prints nothing the agent
/// would act on. Only entries ending with `hookMarker` are ever added or removed; every other hook
/// (another app's, your own scripts, ...) is preserved byte-for-byte in meaning.
final class AgentTurnHookInstaller {
    static let hookMarker = "# fugue-managed-turn-hook-v1"
    static let agyGroupName = "fugue-turn-hooks"
    static let supportedAgents: [CodingAgent] = CodingAgent.allCases.filter { $0.integration.stopEvent != nil }

    struct AgentState: Codable {
        let agent: CodingAgent
        let path: String
        var state: String
    }

    let context: AgentIntegrationContext
    init(_ context: AgentIntegrationContext) { self.context = context }

    func command(for agent: CodingAgent) -> String {
        let cliPath = AgentIntegrationInstaller.quote(context.cli.path)
        let baseArgs = #"{"agent":"\#(agent.rawValue)","event":"Stop"}"#
        let sessionFieldPattern: String = {
            switch agent {
            case .agy, .cursor: return "conversation_id"
            case .claude: return "session_id"
            case .codex, .traex: return "session_id|thread_id"
            default: return "session_id|conversation_id|thread_id"
            }
        }()
        // Forward the agent's canonical session/conversation ID from hook stdin JSON when present
        // so Fugue can reject late `Stop` hooks from an aborted/cleared session without touching a
        // newly active turn or Ask question. Restrict extracted IDs to `[A-Za-z0-9._:-]+` so JSON
        // interpolation is strictly injection-safe and requires zero external runtime beyond `/bin/sh`.
        var script = "if [ -n \"${FUGUE_PANE-}\" ]; then "
            + "p=$(cat 2>/dev/null); "
            + "sid=$(printf '%s' \"$p\" | /usr/bin/sed -nE 's/.*\"(\(sessionFieldPattern))\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9._:-]+)\".*/\\2/p' | /usr/bin/head -n 1); "
            + "if [ -n \"$sid\" ]; then "
            + "a=\"{\\\"agent\\\":\\\"\(agent.rawValue)\\\",\\\"event\\\":\\\"Stop\\\",\\\"session_id\\\":\\\"$sid\\\"}\"; "
            + "else a=\(AgentIntegrationInstaller.quote(baseArgs)); fi; "
            + "\(cliPath) block call agent_hook --args \"$a\" >/dev/null 2>&1; "
            + "else cat >/dev/null 2>&1; fi; "
        // agy reads a decision from every Stop handler; `stop` lets the turn end normally. Cursor reads
        // an object too, and a `followup_message` in it would start another turn, so it gets `{}`.
        switch agent.integration.hookLayout {
        case .namedGroups: script += "printf '{\"decision\":\"stop\"}\\n'"
        case .flat: script += "printf '{}\\n'"
        case .matcherGroups: script += "true"
        }
        return "/bin/sh -c " + AgentIntegrationInstaller.quote(script) + " " + Self.hookMarker
    }

    func status() -> [AgentState] {
        Self.supportedAgents.compactMap { agent in
            guard let url = context.hook(agent) else { return nil }
            let state: String
            if !FileManager.default.fileExists(atPath: url.path) {
                state = "absent"
            } else if let root = try? readJSON(url) {
                let owned = ownedEntries(in: root, agent: agent)
                if owned.isEmpty {
                    state = "absent"
                } else {
                    state = owned.count == 1 && owned[0]["command"] as? String == command(for: agent) ? "current" : "outdated"
                }
            } else {
                state = "unreadable"
            }
            return AgentState(agent: agent, path: url.path, state: state)
        }
    }

    /// Adds (`install: true`) or removes Fugue's Stop hook for each supported agent whose hook file
    /// exists or whose agent is detected. Returns a human-readable line per agent.
    func change(install: Bool, agents: [CodingAgent]? = nil) throws -> [String] {
        var lines: [String] = []
        for agent in agents ?? Self.supportedAgents where Self.supportedAgents.contains(agent) {
            guard let url = context.hook(agent) else { continue }
            let exists = FileManager.default.fileExists(atPath: url.path)
            guard exists || (install && context.detected(agent)) else {
                lines.append("\(agent.label): skipped (not installed)")
                continue
            }
            try checkPath(url)
            var root = try readJSON(url) ?? [:]
            removeOwned(from: &root, agent: agent)
            if install {
                addOwned(to: &root, agent: agent)
                // A file Fugue creates gets Cursor's schema version; an existing one keeps its shape.
                if agent.integration.hookLayout == .flat, !exists { root["version"] = 1 }
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if exists {
                let backup = url.appendingPathExtension("fugue-backup")
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: url, to: backup)
            }
            let data = try AgentHookFileStore.encodeJSONObject(root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
            lines.append("\(agent.label): \(install ? "Stop hook installed" : "Stop hook removed") (\(url.path))")
        }
        return lines
    }

    // MARK: - Document editing

    private func ownedEntries(in root: [String: Any], agent: CodingAgent) -> [[String: Any]] {
        let event = agent.integration.stopEvent ?? "Stop"
        switch agent.integration.hookLayout {
        case .namedGroups:
            let group = root[Self.agyGroupName] as? [String: Any]
            return ((group?[event] as? [[String: Any]]) ?? []).filter(isOwned)
        case .flat:
            return (((root["hooks"] as? [String: Any])?[event] as? [[String: Any]]) ?? []).filter(isOwned)
        case .matcherGroups:
            break
        }
        let groups = ((root["hooks"] as? [String: Any])?[event] as? [[String: Any]]) ?? []
        return groups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.filter(isOwned)
    }

    private func removeOwned(from root: inout [String: Any], agent: CodingAgent) {
        let event = agent.integration.stopEvent ?? "Stop"
        switch agent.integration.hookLayout {
        case .namedGroups:
            root.removeValue(forKey: Self.agyGroupName)
            return
        case .flat:
            guard var hooks = root["hooks"] as? [String: Any], let entries = hooks[event] as? [[String: Any]] else { return }
            let remaining = entries.filter { !isOwned($0) }
            if remaining.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = remaining }
            root["hooks"] = hooks
            return
        case .matcherGroups:
            break
        }
        guard var hooks = root["hooks"] as? [String: Any],
              let groups = hooks[event] as? [[String: Any]] else { return }
        let kept: [[String: Any]] = groups.compactMap { group in
            guard let entries = group["hooks"] as? [[String: Any]] else { return group }
            let remaining = entries.filter { !isOwned($0) }
            if remaining.isEmpty { return nil }
            var copy = group
            copy["hooks"] = remaining
            return copy
        }
        if kept.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = kept }
        root["hooks"] = hooks
    }

    private func addOwned(to root: inout [String: Any], agent: CodingAgent) {
        let entry: [String: Any] = ["type": "command", "command": command(for: agent), "timeout": 5]
        let event = agent.integration.stopEvent ?? "Stop"
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        switch agent.integration.hookLayout {
        case .namedGroups:
            root[Self.agyGroupName] = ["enabled": true, event: [entry]]
            return
        case .flat:
            hooks[event] = ((hooks[event] as? [[String: Any]]) ?? []) + [entry]
        case .matcherGroups:
            hooks[event] = ((hooks[event] as? [[String: Any]]) ?? []) + [["matcher": "*", "hooks": [entry]]]
        }
        root["hooks"] = hooks
    }

    private func isOwned(_ entry: [String: Any]) -> Bool {
        (entry["command"] as? String)?.hasSuffix(Self.hookMarker) == true
    }

    private func readJSON(_ url: URL) throws -> [String: Any]? {
        try AgentHookFileStore.readJSONObject(
            at: url,
            invalidObjectMessage: "Agent hook file must contain a JSON object: " + url.path
        )
    }

    private func checkPath(_ url: URL) throws {
        try AgentHookFileStore.validateScopedPath(
            url,
            under: context.root,
            outsideScopeMessage: "Hook path is outside its selected scope"
        )
    }
}
