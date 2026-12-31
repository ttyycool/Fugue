import CoreFoundation
import Foundation
import FugueCodingAgents
import FugueControlProtocol

/// Installs Fugue's non-blocking interactive question hooks (`PreToolUse` + `PostToolUse` /
/// `PostToolUseFailure`) for Claude Code (`AskUserQuestion`) and Antigravity (`ask_question`).
///
/// Design invariants:
/// - Both `PreToolUse` and `PostToolUse` exit immediately with empty stdout, so the native terminal
///   picker and the Feishu interactive card appear simultaneously; whichever submits first wins.
/// - Guards on both `${FUGUE_PANE-}` and `[ -x '<cli>' ]`, draining stdin and exiting 0 with empty
///   stdout otherwise, so standalone sessions or a moved/uninstalled Fugue never break the tool call.
/// - Only entries ending with a Fugue ask-hook marker (or the `"fugue-ask-hooks"` group in agy) are
///   ever modified; all other hooks and settings are preserved untouched.
final class AgentAskHookInstaller {
    static let hookMarker = "# fugue-managed-ask-hook-v2"
    static let legacyHookMarkers = ["# fugue-managed-ask-hook-v1"]
    static let agyGroupName = "fugue-ask-hooks"
    static let hookTimeoutSeconds = 5
    static let supportedAgents: [CodingAgent] = [.claude, .agy]

    /// `fugue __internal ask-hook --phase`: before the question is shown, or once it is answered.
    enum Phase: String {
        case pre
        case post
    }

    struct HookSpec {
        let eventName: String
        let phase: Phase
    }

    struct AgentState: Codable, Equatable {
        let agent: CodingAgent
        let path: String
        var state: String
    }

    let context: AgentIntegrationContext
    init(_ context: AgentIntegrationContext) { self.context = context }

    func matcher(for agent: CodingAgent) -> String {
        switch agent {
        case .claude: return "AskUserQuestion"
        case .agy: return "ask_question"
        default: return ""
        }
    }

    func hookSpecs(for agent: CodingAgent) -> [HookSpec] {
        switch agent {
        case .claude:
            return [
                HookSpec(eventName: "PreToolUse", phase: .pre),
                HookSpec(eventName: "PostToolUse", phase: .post),
                HookSpec(eventName: "PostToolUseFailure", phase: .post),
            ]
        case .agy:
            return [
                HookSpec(eventName: "PreToolUse", phase: .pre),
                HookSpec(eventName: "PostToolUse", phase: .post),
            ]
        default:
            return []
        }
    }

    func command(for agent: CodingAgent, phase: Phase = .pre) -> String {
        let quotedCLI = AgentIntegrationInstaller.quote(context.cli.path)
        return "if [ -n \"${FUGUE_PANE-}\" ] && [ -x \(quotedCLI) ]; then exec \(quotedCLI) __internal ask-hook --agent \(agent.rawValue) --phase \(phase.rawValue); fi; cat >/dev/null 2>&1 || : \(Self.hookMarker)"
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
                    state = isCurrent(in: root, agent: agent) ? "current" : "outdated"
                }
            } else {
                state = "unreadable"
            }
            return AgentState(agent: agent, path: url.path, state: state)
        }
    }

    func change(install: Bool, agents: [CodingAgent]? = nil) throws -> [String] {
        var lines: [String] = []
        let targetAgents = (agents ?? Self.supportedAgents).filter { Self.supportedAgents.contains($0) }
        for agent in targetAgents {
            guard let url = context.hook(agent) else { continue }
            let exists = FileManager.default.fileExists(atPath: url.path)
            guard exists || (install && context.detected(agent)) else {
                lines.append("\(agent.label): ask hook skipped (not installed)")
                continue
            }
            try checkPath(url)
            var root = try readJSON(url) ?? [:]

            if install {
                if isCurrent(in: root, agent: agent) {
                    lines.append("\(agent.label): ask hook already current (\(url.path))")
                    continue
                }
                let preservedAgyDisabled: Bool = {
                    guard agent == .agy,
                          let existingGroup = root[Self.agyGroupName] as? [String: Any],
                          let num = existingGroup["enabled"] as? NSNumber,
                          CFGetTypeID(num) == CFBooleanGetTypeID() else {
                        return false
                    }
                    return !num.boolValue
                }()
                removeOwned(from: &root, agent: agent)
                addOwned(to: &root, agent: agent, agyDisabled: preservedAgyDisabled)
                try writeJSON(root, to: url, existedBefore: exists)
                lines.append("\(agent.label): ask hook installed (\(url.path))")
            } else {
                let existing = ownedEntries(in: root, agent: agent)
                let hasAgyGroup = (agent == .agy && root[Self.agyGroupName] != nil)
                guard !existing.isEmpty || hasAgyGroup else {
                    lines.append("\(agent.label): ask hook absent (\(url.path))")
                    continue
                }
                removeOwned(from: &root, agent: agent)
                try writeJSON(root, to: url, existedBefore: exists)
                lines.append("\(agent.label): ask hook removed (\(url.path))")
            }
        }
        return lines
    }

    // MARK: - Document Editing

    private static let allManagedEventNames = ["PreToolUse", "PostToolUse", "PostToolUseFailure"]

    private func isCurrent(in root: [String: Any], agent: CodingAgent) -> Bool {
        let specs = hookSpecs(for: agent)
        guard !specs.isEmpty else { return false }
        let totalOwned = ownedEntries(in: root, agent: agent)
        guard totalOwned.count == specs.count else { return false }
        for spec in specs {
            let entries = ownedEntries(in: root, agent: agent, eventName: spec.eventName)
            guard entries.count == 1,
                  entries[0]["command"] as? String == command(for: agent, phase: spec.phase),
                  (entries[0]["timeout"] as? Int) == Self.hookTimeoutSeconds else {
                return false
            }
        }
        return true
    }

    private func ownedEntries(in root: [String: Any], agent: CodingAgent) -> [[String: Any]] {
        Self.allManagedEventNames.flatMap { ownedEntries(in: root, agent: agent, eventName: $0) }
    }

    private func ownedEntries(in root: [String: Any], agent: CodingAgent, eventName: String) -> [[String: Any]] {
        switch agent.integration.hookLayout {
        case .namedGroups:
            let group = root[Self.agyGroupName] as? [String: Any]
            let eventGroups = (group?[eventName] as? [[String: Any]]) ?? []
            return eventGroups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.filter(isOwned)
        case .matcherGroups:
            let eventGroups = ((root["hooks"] as? [String: Any])?[eventName] as? [[String: Any]]) ?? []
            return eventGroups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.filter(isOwned)
        case .flat:
            return []
        }
    }

    private func removeOwned(from root: inout [String: Any], agent: CodingAgent) {
        switch agent.integration.hookLayout {
        case .namedGroups:
            root.removeValue(forKey: Self.agyGroupName)
        case .matcherGroups:
            guard var hooks = root["hooks"] as? [String: Any] else { return }
            for eventName in Self.allManagedEventNames {
                guard let groups = hooks[eventName] as? [[String: Any]] else { continue }
                let kept: [[String: Any]] = groups.compactMap { group in
                    guard let entries = group["hooks"] as? [[String: Any]] else { return group }
                    let remaining = entries.filter { !isOwned($0) }
                    if remaining.isEmpty { return nil }
                    var copy = group
                    copy["hooks"] = remaining
                    return copy
                }
                if kept.isEmpty {
                    hooks.removeValue(forKey: eventName)
                } else {
                    hooks[eventName] = kept
                }
            }
            if hooks.isEmpty {
                root.removeValue(forKey: "hooks")
            } else {
                root["hooks"] = hooks
            }
        case .flat:
            break
        }
    }

    private func addOwned(to root: inout [String: Any], agent: CodingAgent, agyDisabled: Bool) {
        let specs = hookSpecs(for: agent)
        switch agent.integration.hookLayout {
        case .namedGroups:
            var group: [String: Any] = [:]
            for spec in specs {
                let entry: [String: Any] = [
                    "type": "command",
                    "command": command(for: agent, phase: spec.phase),
                    "timeout": Self.hookTimeoutSeconds,
                ]
                group[spec.eventName] = [[
                    "matcher": matcher(for: agent),
                    "hooks": [entry],
                ]]
            }
            group["enabled"] = agyDisabled ? false : true
            root[Self.agyGroupName] = group
        case .matcherGroups:
            var hooks = (root["hooks"] as? [String: Any]) ?? [:]
            for spec in specs {
                let entry: [String: Any] = [
                    "type": "command",
                    "command": command(for: agent, phase: spec.phase),
                    "timeout": Self.hookTimeoutSeconds,
                ]
                let matcherGroup: [String: Any] = [
                    "matcher": matcher(for: agent),
                    "hooks": [entry],
                ]
                hooks[spec.eventName] = ((hooks[spec.eventName] as? [[String: Any]]) ?? []) + [matcherGroup]
            }
            root["hooks"] = hooks
        case .flat:
            break
        }
    }

    private func isOwned(_ entry: [String: Any]) -> Bool {
        guard let cmd = entry["command"] as? String else { return false }
        if cmd.hasSuffix(Self.hookMarker) { return true }
        return Self.legacyHookMarkers.contains { cmd.hasSuffix($0) }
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

    private func writeJSON(_ root: [String: Any], to url: URL, existedBefore: Bool) throws {
        let mode: Any = existedBefore
            ? ((try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) ?? 0o600)
            : 0o600
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try AgentHookFileStore.encodeJSONObject(
            root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
