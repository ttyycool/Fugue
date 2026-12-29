import Foundation
import FugueCodingAgents
import FugueControlProtocol

struct AgentIntegrationContext {
    let root: URL
    let project: Bool
    let cli: URL
    var environment: [String: String] = ProcessInfo.processInfo.environment
    init(root: URL, project: Bool, cli: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        // Foundation standardizes an existing /private/tmp base to /tmp but
        // can retain /private/tmp on a reconstructed, not-yet-existing child.
        // Build every target from one normalized existing base.
        self.root = URL(fileURLWithPath: root.standardizedFileURL.path, isDirectory: true)
        self.project = project
        self.cli = cli
        self.environment = environment
    }
    var scope: String { project ? "project" : "user" }
    func skill(_ agent: CodingAgent) -> URL { root.appendingPathComponent(agent.integration.skill(project: project)) }
    func hook(_ agent: CodingAgent) -> URL? {
        agent.integration.hookFile(project: project).map { root.appendingPathComponent($0) }
    }
    func detected(_ agent: CodingAgent) -> Bool {
        AgentExecutableLocator.isAgentInstalled(agent, in: root, project: project, environment: environment)
    }
}
struct AgentIntegrationItem: Codable {
    let kind: String
    var path: String?
    var state: String
}
struct AgentIntegrationStatus: Codable {
    let id: CodingAgent
    let detected: Bool
    let items: [AgentIntegrationItem]
    var session_naming = false
}
struct AgentIntegrationStep: Codable {
    let harnesses: [CodingAgent]
    let kind: String
    var path: String?
    var change: String
    var reason: String?
}
struct AgentIntegrationReport: Codable {
    let scope: String
    var harnesses: [AgentIntegrationStatus] = []
    var steps: [AgentIntegrationStep] = []
    var dry_run = false
    var action: String?
    var hasConflicts: Bool { steps.contains { ["foreign", "unreadable", "failed"].contains($0.change) } }
    /// A status line alone (`fugue hooks setup`) is not the integration.
    var enabled: Bool { harnesses.contains { $0.items.contains { $0.kind != "status_line" && ["current", "outdated"].contains($0.state) } } }
    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }
}

/// Plans the real files before writing. Shared skills are written once, also those the user linked
/// to one another; foreign hooks/keys and the user's links survive. Each file is written whole or
/// not at all, and one that cannot be stops no other (the server's `integrations.rs` does the same).
final class AgentIntegrationInstaller {
    static let hookMarker = "# fugue-managed-session-start-v1"
    static let skillMarker = "<!-- Installed by fugue skill setup. -->"
    static let agyHookGroupName = "fugue-session-start"
    let context: AgentIntegrationContext
    init(_ context: AgentIntegrationContext) { self.context = context }
    static func quote(_ text: String) -> String { AgentHookFileStore.shellQuote(text) }
    func stub(sessionNaming: Bool = false) throws -> Data {
        guard
            let url = FugueResources.bundle?.url(
                forResource: "SKILL", withExtension: "md", subdirectory: "AgentIntegration")
        else { throw LocalControlFailure("The packaged agent skill is missing") }
        let text = try String(contentsOf: url, encoding: .utf8)
        return Data(
            text.replacingOccurrences(of: "{{FUGUE_CLI}}", with: Self.quote(context.cli.path)).replacingOccurrences(
                of: "{{SESSION_NAMING}}", with: sessionNaming ? "true" : "false"
            ).utf8)
    }
    func hookCommand(_ agent: CodingAgent, sessionNaming: Bool = false) -> String {
        if agent.integration.hookOutputIsJSON {
            let command =
                Self.quote(context.cli.path) + " __internal session-start --agent "
                + agent.rawValue + " --feature-session-naming=" + (sessionNaming ? "true" : "false")
                + " 2>/dev/null || printf '{}\\n'"
            return "/bin/sh -c " + Self.quote(command) + " " + Self.hookMarker
        }
        let command =
            Self.quote(context.cli.path) + " __internal session-start --agent " + agent.rawValue
            + " --feature-session-naming=" + (sessionNaming ? "true" : "false") + " 2>/dev/null || true"
        return "/bin/sh -c " + Self.quote(command) + " " + Self.hookMarker
    }
    private func naming(in data: Data?) -> Bool? {
        guard let data, ownedSkill(data) else { return nil }
        return String(decoding: data, as: UTF8.self).contains("--feature-session-naming=true")
    }
    private func hookNaming(in data: Data?, agent: CodingAgent) -> Bool? {
        if agent.integration.hookLayout == .namedGroups {
            guard let root = try? agyHookDocument(data),
                let command = agyOwnedHandlers(in: root).first?["command"] as? String
            else { return nil }
            return command.contains("--feature-session-naming=true")
        }
        if agent.integration.hookLayout == .flat {
            guard let root = try? cursorHookDocument(data, event: agent.integration.sessionStartEvent),
                let command = cursorOwnedHandlers(in: root, event: agent.integration.sessionStartEvent).first?[
                    "command"] as? String
            else { return nil }
            return command.contains("--feature-session-naming=true")
        }
        guard let (_, _, events) = try? hookDocument(data) else { return nil }
        let owned = events.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.filter(ownedHook)
        guard let command = owned.first?["command"] as? String else { return nil }
        return command.contains("--feature-session-naming=true")
    }
    /// The agent's skill file, or the one of another agent that the user's links lead to; nil when
    /// they lead anywhere else.
    private func skillFile(_ agent: CodingAgent) -> URL? {
        func file(_ agent: CodingAgent) -> URL { context.skill(agent).appendingPathComponent("SKILL.md") }
        func linked(_ file: URL) -> Bool { AgentHookFileStore.firstLink(to: file, under: context.root) != nil }
        let own = file(agent)
        guard linked(own) else { return own }
        let real = AgentHookFileStore.realPath(own.path)
        return CodingAgent.allCases.map(file).first { !linked($0) && AgentHookFileStore.realPath($0.path) == real }
    }
    private func readSkill(_ agent: CodingAgent) throws -> Data? { try skillFile(agent).flatMap(read) }
    /// Whether `file` is a skill some agents have through a link, and one that is not in `selected`
    /// uses it.
    private func isLinkedAndUsed(_ file: URL, beside selected: [CodingAgent]) -> Bool {
        let users = CodingAgent.allCases.filter { skillFile($0) == file }
        return users.contains { file.deletingLastPathComponent().path != context.skill($0).path }
            && users.contains { !selected.contains($0) && context.detected($0) }
    }
    private func configuredNaming(_ agent: CodingAgent) -> Bool? {
        if let choice = naming(in: try? readSkill(agent)) { return choice }
        if let hook = context.hook(agent) { return hookNaming(in: try? read(hook), agent: agent) }
        return nil
    }
    private func installedNaming(_ agent: CodingAgent) -> Bool { configuredNaming(agent) ?? false }
    private func read(_ path: URL) throws -> Data? {
        try AgentHookFileStore.readScopedData(
            at: path, under: context.root, outsideScopeMessage: "Integration path is outside its selected scope")
    }
    private func ownedSkill(_ data: Data) -> Bool { String(decoding: data, as: UTF8.self).contains(Self.skillMarker) }
    private func ownedHook(_ object: [String: Any]) -> Bool {
        (object["command"] as? String)?.hasSuffix(Self.hookMarker) == true && object["type"] as? String == "command"
    }
    private func hookDocument(_ data: Data?) throws -> ([String: Any], [String: Any], [[String: Any]]) {
        guard let data else { return ([:], [:], []) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalControlFailure("Agent settings must contain a JSON object")
        }
        let hooks: [String: Any]
        if let value = root["hooks"] {
            guard let dictionary = value as? [String: Any] else {
                throw LocalControlFailure("Agent hooks must contain a JSON object")
            }
            hooks = dictionary
        } else {
            hooks = [:]
        }
        let events: [[String: Any]]
        if let value = hooks["SessionStart"] {
            guard let array = value as? [[String: Any]], array.allSatisfy({ $0["hooks"] is [[String: Any]] }) else {
                throw LocalControlFailure("SessionStart hooks must contain hook groups")
            }
            events = array
        } else {
            events = []
        }
        return (root, hooks, events)
    }
    private func agyHookDocument(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalControlFailure("Agent settings must contain a JSON object")
        }
        if let value = root[Self.agyHookGroupName] {
            guard let group = value as? [String: Any] else {
                throw LocalControlFailure("Agent hooks must contain a JSON object")
            }
            if let events = group["SessionStart"] {
                guard events is [[String: Any]] else {
                    throw LocalControlFailure("SessionStart hooks must contain hook entries")
                }
            }
        }
        return root
    }
    /// Cursor's `hooks.json`: `{"version": 1, "hooks": {"sessionStart": [{"command": ...}]}}`, flat
    /// entries without matcher groups.
    private func cursorHookDocument(_ data: Data?, event: String) throws -> [String: Any] {
        guard let data else { return [:] }
        if AgentHookFileStore.isASCIIWhitespaceOnly(data) { return [:] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalControlFailure("Agent settings must contain a JSON object")
        }
        if let value = root["hooks"] {
            guard let hooks = value as? [String: Any] else {
                throw LocalControlFailure("Agent hooks must contain a JSON object")
            }
            if let events = hooks[event] {
                guard events is [[String: Any]] else {
                    throw LocalControlFailure(event + " hooks must contain hook entries")
                }
            }
        }
        return root
    }
    private func cursorOwnedHandlers(in root: [String: Any], event: String) -> [[String: Any]] {
        (((root["hooks"] as? [String: Any])?[event] as? [[String: Any]]) ?? []).filter(ownedHook)
    }
    private func agyOwnedHandlers(in root: [String: Any]) -> [[String: Any]] {
        root.keys.sorted().flatMap { key -> [[String: Any]] in
            guard let group = root[key] as? [String: Any], let events = group["SessionStart"] as? [[String: Any]] else {
                return []
            }
            return events.filter(ownedHook)
        }
    }
    private func hookState(_ data: Data?, agent: CodingAgent, naming: Bool) throws -> String {
        if agent.integration.hookLayout == .namedGroups {
            let root = try agyHookDocument(data)
            let owned = agyOwnedHandlers(in: root)
            if owned.isEmpty { return "missing" }
            let group = root[Self.agyHookGroupName] as? [String: Any]
            let groupEvents = (group?["SessionStart"] as? [[String: Any]] ?? []).filter(ownedHook)
            let enabled = (group?["enabled"] as? Bool) ?? true
            return owned.count == 1 && groupEvents.count == 1 && enabled
                && groupEvents[0]["command"] as? String == hookCommand(.agy, sessionNaming: naming)
                && groupEvents[0]["timeout"] as? Int == 5 ? "current" : "outdated"
        }
        if agent.integration.hookLayout == .flat {
            let event = agent.integration.sessionStartEvent
            let owned = cursorOwnedHandlers(in: try cursorHookDocument(data, event: event), event: event)
            if owned.isEmpty { return "missing" }
            return owned.count == 1 && owned[0]["command"] as? String == hookCommand(agent, sessionNaming: naming)
                && owned[0]["timeout"] as? Int == 5 ? "current" : "outdated"
        }
        let (_, _, events) = try hookDocument(data)
        let owned = events.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.filter(ownedHook)
        if owned.isEmpty { return "missing" }
        return owned.count == 1 && owned[0]["command"] as? String == hookCommand(agent, sessionNaming: naming)
            && owned[0]["timeout"] as? Int == 5 ? "current" : "outdated"
    }
    func status() -> AgentIntegrationReport {
        var report = AgentIntegrationReport(scope: context.scope)
        for agent in CodingAgent.allCases {
            let skill = context.skill(agent)
            let choice = installedNaming(agent)
            var items: [AgentIntegrationItem] = []
            do {
                let bytes = try readSkill(agent)
                let expected = try stub(sessionNaming: choice)
                let state =
                    skillFile(agent) == nil ? "linked" : bytes.map { ownedSkill($0) ? ($0 == expected ? "current" : "outdated") : "foreign" } ?? "missing"
                items.append(.init(kind: "skill", path: skill.path, state: state))
            } catch { items.append(.init(kind: "skill", path: skill.path, state: "unreadable")) }
            if let hook = context.hook(agent) {
                do {
                    items.append(
                        .init(
                            kind: "hook", path: hook.path,
                            state: try hookState(read(hook), agent: agent, naming: choice)))
                } catch { items.append(.init(kind: "hook", path: hook.path, state: "unreadable")) }
            } else {
                items.append(.init(kind: "hook", state: "unsupported"))
            }
            report.harnesses.append(
                .init(id: agent, detected: context.detected(agent), items: items, session_naming: choice))
        }
        return report
    }
    private struct Edit { let path: URL, before: Data?, after: Data? }
    func change(
        install: Bool, agents: [CodingAgent]? = nil, dryRun: Bool = false, force: Bool = false,
        sessionNaming: Bool? = nil
    ) throws -> AgentIntegrationReport {
        var selected = agents ?? (install ? CodingAgent.allCases.filter(context.detected) : CodingAgent.allCases)
        if agents == nil, install {
            for candidate in [CodingAgent.codex, .agy, .claude]
            where !selected.contains(where: { skillFile($0) == skillFile(candidate) }) {
                if naming(in: try? readSkill(candidate)) != nil {
                    selected.append(candidate)
                }
            }
        }
        let scopeDefault = CodingAgent.allCases.contains(where: { configuredNaming($0) == true })
        var report = AgentIntegrationReport(
            scope: context.scope, dry_run: dryRun, action: install ? "install" : "remove")
        var edits: [Edit] = []
        for agent in selected where skillFile(agent) == nil {
            report.steps.append(
                .init(
                    harnesses: [agent], kind: "skill", path: context.skill(agent).path, change: "skipped",
                    reason: "Your own link leads to this skill, and Fugue leaves it as it is"))
        }
        let groups = Dictionary(
            grouping: selected.filter { skillFile($0) != nil },
            by: { skillFile($0)?.deletingLastPathComponent().path ?? "" })
        for path in groups.keys.sorted() {
            guard let groupOwners = groups[path] else { continue }
            let owners = groupOwners.sorted { $0.rawValue < $1.rawValue }
            let file = URL(fileURLWithPath: path).appendingPathComponent("SKILL.md")
            if !install, isLinkedAndUsed(file, beside: selected) {
                report.steps.append(
                    .init(
                        harnesses: owners, kind: "skill", path: path, change: "skipped",
                        reason: "Another agent uses the same skill through a link"))
                continue
            }
            do {
                let before = try read(file)
                let choice =
                    sessionNaming ?? naming(in: before) ?? owners.compactMap(configuredNaming).first ?? scopeDefault
                let after = install ? try stub(sessionNaming: choice) : nil
                if let before, !ownedSkill(before), !(install && force) {
                    report.steps.append(
                        .init(
                            harnesses: owners, kind: "skill", path: path, change: "foreign",
                            reason: "A skill named fugue already exists and was not installed by Fugue"))
                    continue
                }
                let action =
                    before == after
                    ? (install ? "unchanged" : "absent") : install ? (before == nil ? "created" : "updated") : "removed"
                report.steps.append(.init(harnesses: owners, kind: "skill", path: path, change: action))
                if before != after { edits.append(.init(path: file, before: before, after: after)) }
            } catch {
                report.steps.append(
                    .init(
                        harnesses: owners, kind: "skill", path: path, change: "unreadable",
                        reason: error.localizedDescription))
            }
        }
        for agent in selected {
            guard let file = context.hook(agent) else {
                report.steps.append(
                    .init(
                        harnesses: [agent], kind: "hook", change: "skipped",
                        reason: agent == .codex
                            ? "Project Codex hooks require account-level setup" : "This agent has no command hooks"))
                continue
            }
            do {
                let before = try read(file)
                let choice =
                    sessionNaming ?? configuredNaming(agent) ?? hookNaming(in: before, agent: agent) ?? scopeDefault
                let oldState = try hookState(before, agent: agent, naming: choice)
                let document: [String: Any]
                switch agent.integration.hookLayout {
                case .namedGroups:
                    var root = try agyHookDocument(before)
                    for key in root.keys {
                        guard var group = root[key] as? [String: Any],
                            let events = group["SessionStart"] as? [[String: Any]]
                        else { continue }
                        let remaining = events.filter { !ownedHook($0) }
                        if remaining.count == events.count { continue }
                        if remaining.isEmpty {
                            group.removeValue(forKey: "SessionStart")
                        } else {
                            group["SessionStart"] = remaining
                        }
                        if key == Self.agyHookGroupName && group["SessionStart"] == nil {
                            root.removeValue(forKey: key)
                        } else if group.isEmpty || (group.count == 1 && group["enabled"] != nil) {
                            root.removeValue(forKey: key)
                        } else {
                            root[key] = group
                        }
                    }
                    if install {
                        var group = (root[Self.agyHookGroupName] as? [String: Any]) ?? [:]
                        group["enabled"] = true
                        var events = (group["SessionStart"] as? [[String: Any]]) ?? []
                        events.append([
                            "type": "command", "command": hookCommand(agent, sessionNaming: choice), "timeout": 5
                        ])
                        group["SessionStart"] = events
                        root[Self.agyHookGroupName] = group
                    }
                    document = root
                case .flat:
                    let event = agent.integration.sessionStartEvent
                    var root = try cursorHookDocument(before, event: event)
                    var hooks = (root["hooks"] as? [String: Any]) ?? [:]
                    var events = ((hooks[event] as? [[String: Any]]) ?? []).filter { !ownedHook($0) }
                    if install {
                        events.append([
                            "type": "command", "command": hookCommand(agent, sessionNaming: choice), "timeout": 5
                        ])
                    }
                    if events.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = events }
                    if hooks.isEmpty && before == nil {
                        root.removeValue(forKey: "hooks")
                    } else {
                        root["hooks"] = hooks
                    }
                    // A file Fugue creates gets Cursor's schema version; an existing one keeps its shape.
                    if before == nil && root["hooks"] != nil { root["version"] = 1 }
                    document = root
                case .matcherGroups:
                    var (root, hooks, events) = try hookDocument(before)
                    events = events.compactMap { group in
                        guard let original = group["hooks"] as? [[String: Any]] else { return group }
                        var copy = group
                        let remaining = original.filter { !ownedHook($0) }
                        if remaining.count == original.count { return group }
                        if remaining.isEmpty { return nil }
                        copy["hooks"] = remaining
                        return copy
                    }
                    if install {
                        events.append([
                            "hooks": [
                                ["type": "command", "command": hookCommand(agent, sessionNaming: choice), "timeout": 5]
                            ]
                        ])
                    }
                    if events.isEmpty {
                        hooks.removeValue(forKey: "SessionStart")
                    } else {
                        hooks["SessionStart"] = events
                    }
                    if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }
                    document = root
                }
                let changed = install ? oldState != "current" : oldState != "missing"
                report.steps.append(
                    .init(
                        harnesses: [agent], kind: "hook", path: file.path,
                        change: changed
                            ? (install ? (oldState == "missing" ? "created" : "updated") : "removed")
                            : (install ? "unchanged" : "absent")))
                if changed {
                    let after = try AgentHookFileStore.encodeJSONObject(document)
                    edits.append(.init(path: file, before: before, after: after))
                }
            } catch {
                report.steps.append(
                    .init(
                        harnesses: [agent], kind: "hook", path: file.path, change: "unreadable",
                        reason: error.localizedDescription))
            }
        }
        for edit in edits where !dryRun {
            do { try apply(edit) } catch {
                // A skill's step names its folder.
                let paths = [edit.path.path, edit.path.deletingLastPathComponent().path]
                for index in report.steps.indices
                where report.steps[index].path.map(paths.contains) == true
                    && ["created", "updated", "removed"].contains(report.steps[index].change) {
                    report.steps[index].change = "failed"
                    report.steps[index].reason = error.localizedDescription
                }
            }
        }
        return report
    }
    /// Writes one file, whole or not at all.
    private func apply(_ edit: Edit) throws {
        guard try read(edit.path) == edit.before else {
            throw LocalControlFailure("Agent configuration changed while installing; refresh and try again")
        }
        let directory = edit.path.deletingLastPathComponent()
        if let after = edit.after {
            let mode = (try? FileManager.default.attributesOfItem(atPath: edit.path.path)[.posixPermissions]) ?? 0o600
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try after.write(to: edit.path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: edit.path.path)
        } else {
            try FileManager.default.removeItem(at: edit.path)
            if directory.lastPathComponent == "fugue",
                (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }
}
